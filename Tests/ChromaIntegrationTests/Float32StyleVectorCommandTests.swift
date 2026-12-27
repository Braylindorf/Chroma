import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
import PrismColorCore
@testable import ChromaUI
import Testing

@MainActor @Suite struct Float32StyleVectorCommandTests {
    private let precise = SIMD4<Float>(0.1 + 0x1p-20, 4097.25, 70000, 1)

    @Test(arguments: ["Merge Down", "Merge Visible", "Flatten Image", "Copy Merged"], ["pixels", "text", "shape"])
    func keptCompositeHasFloat32Color(_ command: String, _ kind: String) throws {
        let (session, point) = try fixture(kind)
        if command == "Copy Merged" {
            _ = NSApplication.shared
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            session.copy(merged: true, to: board)
            let native = try #require(board.data(forType: EditorSession.float32ClipboardType))
            let copy = try DocumentIO.decodeFloat32Clipboard(native)
            let raster = try #require(copy.activeLayer?.raster)
            let bounds = try #require(raster.contentBounds())
            #expect(raster.readFloatPixels(in: bounds).contains(precise))
            #expect(session.history.currentIndex == 0)
            return
        }
        switch command {
        case "Merge Down": session.mergeDown()
        case "Merge Visible": session.mergeVisible()
        default: session.flattenImage()
        }
        #expect(session.history.currentIndex == 1)
        #expect(session.document.layers.count == 1)
        let raster = try #require(session.document.activeLayer?.raster)
        #expect(raster.surface.format == .rgba32f)
        #expect(raster.pixel(atDocument: point) == precise)
        if command == "Flatten Image" {
            #expect(raster.pixel(atDocument: .zero) == SIMD4<Float>(repeating: 1))
        }
        session.undo()
        #expect(session.document.layers.count == 2)
        session.redo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == precise)
    }

    @Test(arguments: [true, false], ["Merge Down", "Merge Visible", "Flatten Image", "Copy Merged"])
    func keptCompositeWithNativeMaskCoverage(_ wordMask: Bool, _ command: String) throws {
        let (session, point) = try fixture("pixels")
        var mask = LayerMask(size: IntSize(width: 1, height: 1), origin: point)
        if wordMask {
            mask.setWordBuffer(GrayMask16(size: mask.size, data: [45123]))
        } else {
            mask.buffer[0, 0] = 173
        }
        let coverage = mask.coverage(atDocument: point)
        let id = try #require(session.document.activeLayerID)
        session.document.updateLayer(id) {
            $0.mask = mask
            $0.layerMaskHidesEffects = true
        }
        let associated = precise * coverage
        let expected = command == "Flatten Image" ? associated + SIMD4(repeating: 1 - coverage) : associated
        let actual: SIMD4<Float>
        switch command {
        case "Copy Merged":
            _ = NSApplication.shared
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            session.copy(merged: true, to: board)
            let data = try #require(board.data(forType: EditorSession.float32ClipboardType))
            let document = try DocumentIO.decodeFloat32Clipboard(data)
            let raster = try #require(document.activeLayer?.raster)
            let bounds = try #require(raster.contentBounds())
            // The masked pixel is the only interior sample with less than full coverage.
            actual = try #require(raster.readFloatPixels(in: bounds).first { $0.z > 1000 && $0.w < 1 })
        default:
            switch command {
            case "Merge Down": session.mergeDown()
            case "Merge Visible": session.mergeVisible()
            default: session.flattenImage()
            }
            #expect(session.document.layers.count == 1)
            actual = try #require(session.document.activeLayer?.raster).pixel(atDocument: point)
        }
        for channel in 0..<4 {
            #expect(abs(actual[channel] - expected[channel]) <= max(expected[channel].ulp * 3, 0.00000003))
        }
    }

    @Test(arguments: [true, false], ["pixels", "text", "shape"])
    func eyedropperKeepsNativeColor(_ allLayers: Bool, _ kind: String) throws {
        let (session, point) = try fixture(kind)
        session.options.paint.eyedropperSampleAllLayers = allLayers
        session.options.paint.eyedropperSampleSize = 1
        let event = ToolEvent(location: point.cgPoint + CGPoint(x: 0.5, y: 0.5))
        let tool = session.tool(for: .eyedropper)
        let before = session.foregroundColor
        tool.mouseDown(event, session)
        tool.resolvePendingPaint(session, includeInProgress: false)
        #expect(session.foregroundColor.simd == precise)
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(session.foregroundColor == before)
    }

    @Test(arguments: ["pixels", "text", "shape"])
    func fullEXRReopensWithFloat32Color(_ kind: String) throws {
        let (session, point) = try fixture(kind)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).exr")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentActions.exportDocument(session.document, format: .exr, options: .init(), to: url)
        let reopened = try DocumentIO.read(from: url)
        #expect(reopened.pixelFormat == .rgba32f)
        #expect(reopened.activeLayer?.raster?.pixel(atDocument: point) == precise)
    }

    @Test(arguments: ["text", "shape", "fill"])
    func rasterizeKeepsVectorColor(_ kind: String) throws {
        let (session, point) = try fixture(kind)
        let id = try #require(session.document.activeLayerID)
        session.rasterizeLayer(id)
        let raster = try #require(session.document.layer(id)?.raster)
        #expect(session.document.layer(id)?.kind == .pixels)
        #expect(raster.surface.format == .rgba32f)
        #expect(raster.pixel(atDocument: point) == precise)
        session.undo()
        #expect(session.document.layer(id)?.kind != .pixels)
    }

    private func fixture(_ kind: String) throws -> (EditorSession, IntPoint) {
        let size = IntSize(width: 58, height: 52)
        let encoding = try RGBEncoding(red: .init(0.64, 0.33), green: .init(0.30, 0.60), blue: .init(0.15, 0.06),
                                       tone: GrayEncoding(transfer: .gamma(1)))
        let icc = try ICCWriter.rgb(encoding, description: "Linear RGB", copyright: "Chroma")
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f)
        let origin = IntPoint(x: 10, y: 10)
        let color = RGBA(precise)
        let content: LayerContent
        var point = origin
        switch kind {
        case "fill":
            content = .solidColor(color)
        case "text":
            var text = TextContent(string: "H", fontSize: 34, color: color, origin: origin.cgPoint)
            text.isUnderlined = true
            let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: .rgba32f)
            let bounds = try #require(raster.contentBounds())
            let index = try #require(raster.readFloatPixels(in: bounds).firstIndex { $0.w == 1 })
            point = IntPoint(x: bounds.x + index % bounds.width, y: bounds.y + index / bounds.width)
            content = .text(text, rendered: raster)
        case "shape":
            let shape = ShapeContent(kind: .rectangle(cornerRadius: 0),
                                     rect: CGRect(x: 8.25, y: 8.25, width: 36, height: 30), fill: color,
                                     stroke: RGBA(r: 0.38241, g: 0.70157, b: 0.91331), strokeWidth: 1)
            content = .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: .rgba32f))
        default:
            var raster = RasterContent(format: .rgba32f)
            raster.surface.fill(premultiplied: precise, in: IntRect(origin: origin, size: IntSize(width: 15, height: 15)))
            content = .pixels(raster)
        }
        var layer = Layer(name: "Styled", content: content)
        if kind != "fill" {
            var style = LayerStyle()
            style.stroke = StrokeEffect()
            layer.style = style
        }
        document.layers = [.pixels("Transparent", format: .rgba32f), layer]
        document.setActiveLayer(layer.id)
        let defaults = TestDefaults.make("float32-style")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return (EditorSession(document: document, name: "Float32", app: app, viewDefaults: defaults), point)
    }
}
