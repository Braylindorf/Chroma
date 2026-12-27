import ChromaCore
import ChromaRender
@testable import ChromaTools
import CoreGraphics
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
            // Past its limit the whole edit is refused. Below it the mask follows the canvas.
            #expect(resized.size == (mask.is16Bit ? size : oversized))
            #expect(resized.activeLayer?.mask?.bounds.size == resized.size)
            #expect((resized.activeLayer?.mask?.revision == mask.revision) == mask.is16Bit)
            if !mask.is16Bit { #expect(resized.activeLayer?.mask?.buffer.data.last == 171) }
        }
        #expect(!ImageOps.canMapMask(byte, mapping: ImageMapping(CGAffineTransform(scaleX: 40_000, y: 40_000))))
        #expect(ImageOps.canMapMask(byte, mapping: ImageMapping(CGAffineTransform(scaleX: 32_768, y: 32_768))))
    }

    /// Flips and quarter turns keep the mask's size, so no limit may leave it behind the pixels.
    @Test(arguments: [false, true])
    func flipsAndTurnsCarryALargeMask(word: Bool) throws {
        let size = IntSize(width: 8200, height: 8200)
        var samples = GrayBuffer(size: size, value: 255)
        samples[0, 0] = 7
        samples[8199, 0] = 90
        var mask = LayerMask(size: size, fill: 255)
        if word {
            mask.setWordBuffer(GrayMask16(size: size, data: samples.data.map { UInt16($0) * 257 }))
        } else {
            mask.buffer = samples
        }
        var layer = Layer.pixels("Mask", format: word ? .rgba16u : .rgba8)
        layer.withPixels { $0.surface.fill(premultiplied: SIMD4(1, 0, 0, 1), in: IntRect(x: 0, y: 0, width: 1, height: 1)) }
        layer.mask = mask
        let session = EditorSession(document: Document(size: size, pixelFormat: word ? .rgba16u : .rgba8, layers: [layer]),
                                    name: "Large mask", app: AppModel())
        session.flipCanvas(horizontal: true)
        #expect(session.history.current.name == "Flip Canvas Horizontal")
        func sample(_ x: Int, _ y: Int) -> Int? {
            guard let mask = session.document.activeLayer?.mask else { return nil }
            return mask.wordBuffer.map { Int($0.data[y * size.width + x]) / 257 } ?? Int(mask.buffer[x, y])
        }
        #expect(sample(8199, 0) == 7 && sample(0, 0) == 90)
        session.rotateCanvas(.clockwise90)
        #expect(sample(8199, 8199) == 7 && sample(8199, 0) == 90)
    }

    @Test func aTurnThatCannotCarryItsMaskSaysSoAndChangesNothing() throws {
        let size = IntSize(width: 8000, height: 8000)
        var mask = LayerMask(size: size, fill: 255)
        mask.setWordBuffer(GrayMask16(size: size, value: 44171))
        var layer = Layer.pixels("Mask", format: .rgba16u)
        layer.mask = mask
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, layers: [layer]),
                                    name: "Large mask", app: AppModel())
        let steps = session.history.entries.count
        session.rotateCanvas(.arbitrary(degrees: 30))
        #expect(session.document.size == size)
        #expect(session.history.entries.count == steps)
        #expect(session.statusMessage?.contains("mask") == true)
    }

}
