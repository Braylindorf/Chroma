import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite struct MaskCommandTests {
    enum Command: String, CaseIterable {
        case fill = "Fill"
        case pattern = "Fill with Pattern"
        case stroke = "Stroke"
        case clear = "Clear"
    }

    private let size = IntSize(width: 5, height: 4)
    private let point = IntPoint(x: 1, y: 1)
    private let edge = IntPoint(x: 2, y: 1)
    private let unselected = IntPoint(x: 3, y: 1)
    private let color = RGBA(r: 1, g: 0, b: 0)
    private let opacity: Float = 0.625

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], Command.allCases)
    func nativePixelsMatchThePixelOperation(format: PixelFormat, command: Command) throws {
        for selection: UInt8? in [nil, 255, 128] {
            let session = fixture(format: format, selection: selection)
            let before = try #require(session.document.activeLayer?.mask)
            var expected = try #require(session.document.activeLayer?.raster)
            let selected = session.document.selection
            switch command {
            case .fill: PixelOps.fill(&expected, canvas: size, selection: selected, color: color, opacity: opacity)
            case .pattern: PatternOps.fill(&expected, canvas: size, selection: selected, pattern: pattern, opacity: opacity)
            case .stroke:
                if let selected {
                    PixelOps.stroke(&expected, canvas: size, selection: selected, width: 1, color: color, location: .inside, opacity: opacity)
                }
            case .clear: PixelOps.clear(&expected, canvas: size, selection: selected)
            }
            run(command, in: session, deleteKey: false)
            let after = try #require(session.document.activeLayer?.raster)
            let coordinate = TileCoord(x: 0, y: 0)
            let actualBytes = after.surface.tiles[coordinate]?.withUnsafeBytes { Array($0) }
            let expectedBytes = expected.surface.tiles[coordinate]?.withUnsafeBytes { Array($0) }
            #expect(actualBytes == expectedBytes)
            #expect(session.document.activeLayer?.mask?.revision == before.revision)
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u], Command.allCases)
    func maskCoverageUndoAndRedo(format: PixelFormat, command: Command) throws {
        for selection: UInt8? in [nil, 255, 128] {
            for outside: UInt8 in [0, 255] {
                let session = fixture(format: format, selection: selection, outside: outside)
                session.paintTarget = .mask
                let before = try #require(session.document.activeLayer?.mask)
                let pixels = try #require(session.document.activeLayer?.raster?.surface.storageRevision)
                if selection == nil, command == .clear {
                    #expect(session.deleteSelectedPixelsIfPossible())
                    #expect(session.document.layers.count == 1)
                    session.undo()
                    #expect(session.document.activeLayer?.mask?.revision == before.revision)
                    continue
                }
                run(command, in: session)
                let after = try #require(session.document.activeLayer?.mask)
                let expectsEdit = command != .stroke || selection != nil
                #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
                #expect(after.identity == before.identity)
                #expect(after.is16Bit == before.is16Bit)
                #expect(after.defaultValue == outside)
                #expect(session.history.entries.count == (expectsEdit ? 2 : 1))
                if !expectsEdit {
                    #expect(after.revision == before.revision)
                    #expect(session.statusMessage != nil)
                    continue
                }

                let pointWeight = Float(selection ?? 255) / 255
                #expect(after.code(atDocument: point) == expected(command, over: before, at: point, weight: pointWeight))
                #expect(after.code(atDocument: edge) == expected(command, over: before, at: edge, weight: 1))
                if selection != nil {
                    #expect(after.code(atDocument: unselected) == before.code(atDocument: unselected))
                }
                #expect(IntRect(size: after.size).offset(by: after.origin).contains(point) || command == .clear && outside == 0)
                #expect(session.history.current.name == command.rawValue)
                session.undo()
                #expect(session.document.activeLayer?.mask?.revision == before.revision)
                #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
                session.redo()
                #expect(session.document.activeLayer?.mask?.revision == after.revision)
            }
        }
    }

    @Test(arguments: [LayerKind.adjustment, .text, .shape, .group], Command.allCases)
    func standaloneLayerMasks(kind: LayerKind, command: Command) throws {
        let session = fixture(format: .rgba16u, selection: 255, kind: kind)
        session.paintTarget = .mask
        #expect(session.availability.fill == nil)
        #expect(session.availability.solidFill == nil)
        #expect(session.availability.clearPixels == nil)
        let before = try #require(session.document.activeLayer?.mask)
        run(command, in: session)
        #expect(session.history.current.name == command.rawValue)
        #expect(session.document.activeLayer?.kind == kind)
        #expect(session.document.activeLayer?.mask?.code(atDocument: edge) == expected(command, over: before, at: edge, weight: 1))
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u], Command.allCases)
    func lockedAndNoOpEditsKeepStorage(format: PixelFormat, command: Command) throws {
        for locks: LayerLocks in [.pixels, .transparency] {
            let session = fixture(format: format, selection: 128, locks: locks, empty: locks == .transparency)
            session.paintTarget = .mask
            let before = try #require(session.document.activeLayer?.mask)
            let pixels = session.document.activeLayer?.raster?.surface.storageRevision
            run(command, in: session, noOp: locks == .transparency)
            let after = try #require(session.document.activeLayer?.mask)
            #expect((session.statusMessage != nil) == (locks == .pixels))
            #expect(session.history.entries.count == 1)
            #expect(after.origin == before.origin)
            #expect(after.revision == before.revision)
            #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
            if let data = before.wordBuffer?.data, let result = after.wordBuffer?.data {
                #expect(data.withUnsafeBufferPointer { $0.baseAddress } == result.withUnsafeBufferPointer { $0.baseAddress })
            } else {
                #expect(before.buffer.data.withUnsafeBufferPointer { $0.baseAddress } == after.buffer.data.withUnsafeBufferPointer { $0.baseAddress })
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func maskTargetLeavesClipboardAndLayerViaCommandsOnPixels(format: PixelFormat) throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        enum ClipboardCommand: CaseIterable { case cut, layerViaCut, layerViaCopy }
        for command in ClipboardCommand.allCases {
            let session = fixture(format: format, selection: 255)
            let source = try #require(session.document.activeLayerID)
            let before = try #require(session.document.activeLayer?.mask)
            session.paintTarget = .mask
            switch command {
            case .cut: session.cut(to: pasteboard)
            case .layerViaCut: session.layerVia(cut: true)
            case .layerViaCopy: session.layerVia(cut: false)
            }
            #expect(session.document.layer(source)?.mask?.revision == before.revision)
            #expect(session.document.layer(source)?.raster?.pixel(atDocument: point).w == (command == .layerViaCopy ? 1 : 0))
            #expect(session.history.entries.count == 2)
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func maskFillBlendsCoverageAndOutsideStrokePaintsBeyondSelection(format: PixelFormat) throws {
        let session = fixture(format: format, selection: 128, locks: .transparency)
        session.paintTarget = .mask
        let original = try #require(session.document.activeLayer?.mask)
        let layer = try #require(session.document.activeLayerID)
        let pixels = session.document.activeLayer?.raster?.surface.storageRevision
        let pigment = RGBA(r: 1, g: 0, b: 0, a: 0.5)
        session.fillSelection(with: pigment, opacity: opacity, blendMode: .multiply, preserveTransparency: true)
        let amount = pigment.a * opacity
        let expected = original.coverage(atDocument: edge) * (1 - amount + 0.299 * amount)
        let code = format == .rgba16u ? UInt16((expected * 65535).rounded()) : UInt16((expected * 255).rounded()) * 257
        #expect(session.document.layer(layer)?.mask?.code(atDocument: edge) == code)
        #expect(session.document.layer(layer)?.raster?.surface.storageRevision == pixels)

        session.undo()
        session.strokeSelection(width: 1, color: .black, location: .outside)
        #expect(session.document.activeLayer?.mask?.code(atDocument: edge) == original.code(atDocument: edge))
        #expect(session.document.activeLayer?.mask?.code(atDocument: unselected) == 0)
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
    }

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16])
    func clearEditsMaskWithNativeInks(format: CMYKFormat) throws {
        var document = Document(size: size, inkFormat: format, profile: try .generic())
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { layer in
            var mask = LayerMask(size: size)
            if format == .cmyk16 { mask.promoteTo16Bit() }
            layer.mask = mask
            layer.locks = .transparency
        }
        var plane = GrayBuffer(size: size)
        plane[point.x, point.y] = 128
        document.selection = Selection(mask: plane)
        let session = makeSession(document)
        session.paintTarget = .mask
        let oldSample = session.document.activeLayer?.inkRaster?.sample(at: point)
        session.clearSelectedPixels()
        let remaining: UInt16 = 127 * 257
        #expect(session.document.activeLayer?.mask?.code(atDocument: point) == remaining)
        #expect(session.document.activeLayer?.inkRaster?.sample(at: point) == oldSample)
        #expect(session.history.current.name == "Clear")
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func clearMenuWithoutSelectionClearsMaskAndLeavesPixelsIntact(format: PixelFormat) throws {
        let session = fixture(format: format, selection: nil)
        session.paintTarget = .mask
        let before = try #require(session.document.activeLayer?.mask)
        let pixels = try #require(session.document.activeLayer?.raster?.surface.storageRevision)
        #expect(session.availability.clearPixels == nil)
        session.clearSelectedPixels()
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point).w == 1)
        #expect(session.document.activeLayer?.mask?.code(atDocument: point) == 0)
        #expect(session.document.activeLayer?.mask?.code(atDocument: edge) == 0)
        #expect(session.history.current.name == "Clear")
        session.undo()
        #expect(session.document.activeLayer?.mask?.revision == before.revision)
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == pixels)
    }

    private var pattern: ChromaCore.Pattern {
        ChromaCore.Pattern(name: "Red", size: .init(width: 2, height: 1),
                words: [SIMD4(0, 33017, 0, 54019), SIMD4(65535, 0, 0, 65535)])
    }

    private func run(_ command: Command, in session: EditorSession, deleteKey: Bool = true, noOp: Bool = false) {
        switch command {
        case .fill: session.fillSelection(with: noOp ? .black : color, opacity: opacity)
        case .pattern:
            let used = noOp ? ChromaCore.Pattern(name: "Black", buffer: PixelBuffer(width: 1, height: 1, fill: .black)) : pattern
            session.fillSelection(with: used, opacity: opacity)
        case .stroke: session.strokeSelection(width: 1, color: noOp ? .black : color, location: .inside, blendMode: .normal, opacity: opacity)
        case .clear:
            if deleteKey { #expect(session.deleteSelectedPixelsIfPossible()) }
            else { session.clearSelectedPixels() }
        }
    }

    private func expected(_ command: Command, over mask: LayerMask, at p: IntPoint, weight: Float) -> UInt16 {
        let old = mask.coverage(atDocument: p)
        let luma: Float = command == .pattern && p.x.isMultiple(of: 2) ? 0.587 * 33017 / 65535 : 0.299
        let alpha: Float = command == .pattern && p.x.isMultiple(of: 2) ? 54019.0 / 65535 : 1
        let k = command == .clear ? weight : weight * opacity * alpha
        let result = old * (1 - k) + (command == .clear ? 0 : luma) * k
        return mask.is16Bit ? UInt16((result * 65535).rounded()) : UInt16((result * 255).rounded()) * 257
    }

    private func fixture(format: PixelFormat, selection: UInt8?, outside: UInt8 = 255, kind: LayerKind = .pixels,
                         locks: LayerLocks = [], empty: Bool = false) -> EditorSession {
        var document = Document(size: size, pixelFormat: format)
        let raster = RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: format)
        let content: LayerContent = switch kind {
        case .adjustment: .adjustment(.invert)
        case .text: .text(.init(string: "Test"), rendered: raster)
        case .shape: .shape(.init(kind: .rectangle(cornerRadius: 0), rect: .zero), rendered: raster)
        case .group: .group(GroupContent(children: [Layer(name: "Child", content: .pixels(raster))]))
        default: .pixels(raster)
        }
        var layer = Layer(name: "Source", content: content)
        layer.locks = locks
        var mask = LayerMask(size: .init(width: 2, height: 2), fill: empty ? 0 : outside, origin: edge)
        if !empty { mask.buffer[0, 0] = 159 }
        if format == .rgba16u {
            mask.promoteTo16Bit()
            if !empty { mask.wordBuffer?.data[0] = 40873 }
        }
        layer.mask = mask
        document.insert(layer, above: document.activeLayerID)
        document.setActiveLayer(layer.id)
        if let selection {
            var plane = GrayBuffer(size: size)
            plane[point.x, point.y] = selection
            plane[edge.x, edge.y] = 255
            document.selection = Selection(mask: plane)
        }
        return makeSession(document)
    }

    private func makeSession(_ document: Document) -> EditorSession {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("mask-commands")), files: [])
        return EditorSession(document: document, name: "Mask Commands", app: app)
    }
}
