import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16PathPaintTests {
    private let size = IntSize(width: 290, height: 32)
    private let point = IntPoint(x: 9, y: 11)
    private let original = SIMD4<UInt16>(60119, 43117, 591, 7)
    private let pigment = RGBA(r: 0.89173, g: 0.25119, b: 0.75617, a: 0.35191)

    @Test(arguments: [false, true])
    func fillPathKeepsNativeColorAndWordMaskPrecision(mask: Bool) throws {
        let path = VectorPath(name: "Rectangle", subpaths: [Subpath(anchors: [CGPoint(x: 7, y: 8),
            CGPoint(x: 16, y: 8), CGPoint(x: 16, y: 18), CGPoint(x: 7, y: 18)].map { PathAnchor($0) }, isClosed: true)])
        let session = fixture(path, mask: mask)
        let before = try #require(session.document.activeLayer)
        #expect(PathOps.fillUnavailableReason(in: session.document, target: session.paintTarget) == nil)
        let opacity = 0.69827
        let color = mask ? RGBA(white: pigment.r, a: pigment.a) : pigment
        session.fillPath(color: color, opacity: opacity)
        let after = try #require(session.document.activeLayer)
        let coverage = Double(color.a) * opacity * (131.0 / 255)
        if mask {
            let baseline = Double(51933) / 65535
            let code = Exact16ResamplingReference.code(Double(color.r) * coverage + baseline * (1 - coverage))
            let actual = try #require(after.mask?.code(atDocument: point))
            #expect(abs(Int(actual) - Int(code)) <= 1)
            #expect(after.mask?.code(atDocument: .init(x: 10, y: 11)) == 51933)
        } else {
            let expected = composite(coverage: coverage, pigment: color)
            let pixel = try #require(after.raster?.exact16Pixel(at: point))
            for c in 0..<4 { #expect(abs(Int(pixel[c]) - Int(expected[c])) <= 1) }
        }
        try verifyHistory(session, before: before, after: after)
    }

    @Test func strokePathAccumulatesDisconnectedContoursInOneNativeStroke() throws {
        let center = CGPoint(x: 9.5, y: 11.5)
        // Two coincident point contours exercise restarting the centerline without reencoding its first dab.
        let mark = Subpath(anchors: [PathAnchor(center)])
        let session = fixture(VectorPath(name: "Dots", subpaths: [mark, mark]), mask: false)
        let before = try #require(session.document.activeLayer)
        session.app.foregroundColor = pigment
        var pencil = session.options.paint.pencil
        pencil.diameter = 1
        pencil.opacity = 0.67197
        pencil.flow = 1
        session.options.paint.pencil = pencil
        #expect(PathOps.strokeUnavailableReason(in: session.document, target: .pixels, tool: .pencil) == nil)
        session.strokePath(with: .pencil)
        let after = try #require(session.document.activeLayer)
        let actual = try #require(after.raster?.exact16Pixel(at: point))
        let expected = composite(coverage: Double(pigment.a) * Double(Float(pencil.opacity)) * 131 / 255, pigment: pigment)
        for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1) }
        #expect(session.history.current.name == "Stroke Path")
        try verifyHistory(session, before: before, after: after)
    }

    @Test(arguments: PathOps.strokeTools.filter { ![.brush, .pencil, .eraser].contains($0) })
    func contourStateMatchesSeparateStrokesAndCommitsOnce(tool: ToolID) throws {
        let size = IntSize(width: 288, height: 24)
        let area = IntRect(x: 0, y: 0, width: 42, height: size.height)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: area) { p, _ in
            SIMD4(UInt16(1003 + p.x * 1301), UInt16(2571 + p.y * 2089), UInt16(7031 + p.x * p.y * 37 + (p.x % 2) * 21831), 43817)
        }
        let hidden = IntPoint(x: 270, y: 18)
        raster.editExact16(in: IntRect(x: hidden.x, y: hidden.y, width: 1, height: 1)) { _, _ in
            SIMD4(677, 21445, 43573, 0)
        }
        let layer = Layer(name: "Retouch", content: .pixels(raster))
        let document = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        let session = EditorSession(document: document, name: "Contour State", app: AppModel())
        let reference = EditorSession(document: document, name: "Independent Strokes", app: AppModel())
        let contours = [
            Subpath(anchors: [PathAnchor(CGPoint(x: 9.5, y: 9.5)), PathAnchor(CGPoint(x: 22.5, y: 9.5))]),
            Subpath(anchors: [PathAnchor(CGPoint(x: 20.5, y: 12.5)), PathAnchor(CGPoint(x: 10.5, y: 12.5))])
        ]
        for editor in [session, reference] {
            var tip = BrushSettings(diameter: 7, hardness: 1)
            tip.opacity = 0.61
            editor.options.paint.patternStampAligned = false
            editor.options.paint.patternStamp = tip
            editor.options.paint.retouch = tip
            editor.options.paint.retouchSampleAllLayers = true
            editor.options.paint.toning = tip
            editor.options.paint.healing = tip
            editor.options.paint.colorReplacement.brush = tip
            editor.options.paint.backgroundEraser.brush = tip
            editor.foregroundColor = RGBA(r: 0.91, g: 0.26, b: 0.11)
        }
        for contour in contours {
            PathOps.stroke(VectorPath(name: "Single", subpaths: [contour]), in: reference, with: tool)
        }
        session.document.editPath(VectorPath(name: "Both", subpaths: contours))
        let before = session.history.current.id
        #expect(PathOps.strokeUnavailableReason(in: session.document, target: .pixels, tool: tool) == nil)
        session.strokePath(with: tool)
        let after = try #require(session.document.activeLayer?.raster)
        let expected = try #require(reference.document.activeLayer?.raster)
        #expect(session.history.current.id != before)
        #expect(session.history.current.name == "Stroke Path")
        for y in 0..<size.height {
            for x in 0..<48 {
                let point = IntPoint(x: x, y: y)
                #expect(after.exact16Pixel(at: point) == expected.exact16Pixel(at: point))
            }
        }
        let distant = TileCoord(x: 1, y: 0)
        #expect(after.surface.tiles[distant]?.storage === raster.surface.tiles[distant]?.storage)
        session.undo()
        #expect(session.history.current.id == before)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                after.surface.tiles[.init(x: 0, y: 0)]?.storage)
    }

    private func composite(coverage: Double, pigment: RGBA) -> SIMD4<UInt16> {
        let front = SIMD4(Double(pigment.r) * coverage, Double(pigment.g) * coverage, Double(pigment.b) * coverage, coverage)
        return Exact16ResamplingReference.encoded(front + Exact16ResamplingReference.associated(original) * (1 - coverage))
    }

    private func verifyHistory(_ session: EditorSession, before: Layer, after: Layer) throws {
        let distant = TileCoord(x: 1, y: 0)
        #expect(before.raster?.surface.tiles[distant]?.storage === after.raster?.surface.tiles[distant]?.storage)
        #expect(before.raster?.surface.tiles[distant]?.version == after.raster?.surface.tiles[distant]?.version)
        #expect(after.raster?.exact16Pixel(at: .init(x: 10, y: 11)) == SIMD4(original.x, original.y, original.z, 0))
        let coord = TileCoord(x: 0, y: 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === before.raster?.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == before.mask?.wordBuffer)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === after.raster?.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == after.mask?.wordBuffer)
    }

    private func fixture(_ path: VectorPath, mask: Bool) -> EditorSession {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 0, y: 11, width: size.width, height: 1)) { p, _ in
            p.x == 10 ? SIMD4(original.x, original.y, original.z, 0) : original
        }
        var layer = Layer(name: "Exact", content: .pixels(raster))
        if mask {
            var word = LayerMask(size: .zero)
            word.setWordBuffer(GrayMask16(size: size, value: 51933))
            layer.mask = word
        }
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        document.editPath(path)
        var selection = GrayBuffer(size: size)
        selection[point.x, point.y] = 131
        document.selection = Selection(mask: selection)
        let session = EditorSession(document: document, name: "Exact Paths", app: AppModel())
        session.paintTarget = mask ? .mask : .pixels
        return session
    }
}
