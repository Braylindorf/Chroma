import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16RemainingGateTests {
    @Test func commandsAndBuiltToolsRecognizeExactRastersInHalfFloatDocuments() throws {
        let size = IntSize(width: 14, height: 11)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in SIMD4(27293, 60317, 1339, 42171) }
        let exact = Layer(name: "Exact", content: .pixels(raster))
        let half = Layer.pixels("Half", format: .rgba16f)
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [half, exact])
        document.setActiveLayer(exact.id)
        let session = EditorSession(document: document, name: "Exact gates", app: AppModel())
        let engine = FilterEngine()
        let entry = session.history.current.id
        for kind in FilterKind.allCases {
            #expect(session.filterReason(kind, observed: true) == nil)
            // Exercise the engine as well without changing the session's history.
            var candidate = raster
            try engine.apply(kind.defaultValue(), to: &candidate, canvas: size, selection: nil)
        }
        #expect(session.history.current.id == entry)
        let coord = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === raster.surface.tiles[coord]?.storage)

        for tool in ToolID.allCases where tool.isBuilt {
            #expect(session.observedToolUnavailableReason(tool) == nil, "\(tool)")
        }
        #expect(session.inkReason(.transform) == nil)
        #expect(session.inkReason(.pattern) == nil)
        #expect(session.history.current.id == entry)
    }

    @Test func trimRetainsSubHalfFloatCoverageAndMovesMaskWords() throws {
        let size = IntSize(width: 20, height: 16)
        let near = IntPoint(x: 6, y: 5)
        let far = IntPoint(x: 10, y: 8)
        let pixel = SIMD4<UInt16>(37213, 931, 57793, 1)
        let hidden = SIMD4<UInt16>(60013, 2831, 5123, 0)
        var raster = RasterContent(format: .rgba16u)
        let bounds = IntRect(x: near.x, y: near.y, width: 5, height: 4)
        raster.editExact16(in: bounds) { p, _ in p == near || p == far ? pixel : hidden }
        var mask = LayerMask(size: .zero, origin: near)
        mask.setWordBuffer(GrayMask16(size: bounds.size, value: 17))
        var layer = Layer(name: "Exact", content: .pixels(raster))
        layer.mask = mask
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, layers: [layer]),
                                    name: "Trim", app: AppModel())
        session.trimTransparent()
        #expect(session.document.size == bounds.size)
        #expect(session.document.activeLayer?.mask?.code(atDocument: .zero) == 17)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .zero) == pixel)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: IntPoint(x: 1, y: 1)) == hidden)
        session.undo()
        #expect(session.document.size == size)
        #expect(session.document.activeLayer?.mask?.origin == near)
        session.redo()
        #expect(session.document.size == bounds.size)
    }

    @Test func rasterizeSolidFillUsesTheAuthoredColor() throws {
        let size = IntSize(width: 14, height: 11)
        let color = RGBA(r: 0.81375, g: 0.12387, b: 0.64431, a: 0.40589)
        let layer = Layer(name: "Fill", content: .solidColor(color))
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, layers: [layer]),
                                    name: "Rasterize", app: AppModel())
        #expect(session.availability.rasterize == nil)
        session.rasterizeLayer(layer.id)
        let actual = try #require(session.document.activeLayer?.raster?.exact16Pixel(at: .zero))
        for c in 0..<4 {
            let expected = Exact16ResamplingReference.code(Double(color.simd[c]))
            #expect(abs(Int(actual[c]) - Int(expected)) <= 1)
        }
        session.undo()
        #expect(session.document.activeLayer?.kind == .solidColor)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .zero) == actual)
    }


    @Test func denseMaskLimitAppliesToByteAndWordResampling() throws {
        let size = IntSize(width: 1, height: 1)
        let oversized = IntSize(width: 8193, height: 8193)
        let byte = LayerMask(size: size, fill: 171)
        var word = byte
        word.setWordBuffer(GrayMask16(size: size, value: 44171))
        for mask in [byte, word] {
            var layer = Layer.pixels("Mask", format: mask.is16Bit ? .rgba16u : .rgba16f)
            layer.mask = mask
            let doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
            let resized = ImageOps.resizeImage(doc, to: oversized, interpolation: .bilinear)
            #expect(resized.activeLayer?.mask?.bounds == mask.bounds)
            #expect(resized.activeLayer?.mask?.revision == mask.revision)
            #expect(resized.size == (mask.is16Bit ? size : oversized))
        }
    }

}
