import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16PerspectiveCropTests {
    @Test func perspectiveCropRectifiesWordsAndRetainsMaskIdentity() throws {
        let size = IntSize(width: 49, height: 43)
        let target = IntSize(width: 22, height: 23)
        let source = IntRect(x: 3, y: 5, width: 42, height: 30)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: source) { p, _ in
            let alpha: UInt16 = if p.y < 12 { 2 } else if p.x.isMultiple(of: 7) { 0 } else { 48167 }
            return SIMD4(UInt16(33317 + p.x * 503), UInt16(59369 - p.y * 931), UInt16(1237 + p.y * 801), alpha)
        }
        let wordRect = IntRect(x: 10, y: 9, width: 28, height: 21)
        var mask = LayerMask(size: .zero, fill: 37, origin: wordRect.origin)
        mask.setWordBuffer(GrayMask16(size: wordRect.size, data: (0..<wordRect.area).map { UInt16(771 + $0 * 73) }))
        var layer = Layer(name: "Perspective", content: .pixels(raster))
        layer.mask = mask
        let doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        let session = EditorSession(document: doc, name: "Perspective Crop", app: AppModel())
        session.options.selection.interpolation = .bilinear
        session.options.selection.perspectiveWidth = Double(target.width)
        session.options.selection.perspectiveHeight = Double(target.height)
        #expect(session.observedToolUnavailableReason(.perspectiveCrop) == nil)
        session.setActiveTool(.perspectiveCrop)
        let tool = session.activeTool
        for corner in [CGPoint(x: 9, y: 5), CGPoint(x: 39, y: 5), CGPoint(x: 45, y: 35), CGPoint(x: 3, y: 35)] {
            let event = ToolEvent(location: corner)
            tool.mouseDown(event, session)
            tool.mouseUp(event, session)
        }
        try #require(tool.keyDown(.return, modifiers: [], session))
        #expect(!tool.hasPendingState)
        #expect(session.document.size == target)
        let output = try #require(session.document.activeLayer?.raster)
        let outputMask = try #require(session.document.activeLayer?.mask)
        #expect(output.surface.format == .rgba16u)
        #expect(outputMask.wordBuffer != nil)
        #expect(outputMask.identity == mask.identity)
        // Symmetric trapezoid: width grows by 42/30 from top to bottom. The inverse
        // homography maps the destination center line to x=24 at every height.
        let inverse = { (x: Double, y: Double) -> CGPoint in
            let u = x / Double(target.width), v = y / Double(target.height)
            let z = 1 - (2.0 / 7) * v
            return CGPoint(x: 24 + (u - 0.5) * 30 / z, y: 5 + (30 * 5.0 / 7) * v / z)
        }
        for y in 0..<target.height {
            for x in 0..<target.width {
                let point = IntPoint(x: x, y: y)
                let expected = Exact16ResamplingReference.encoded(Exact16ResamplingReference.sample(
                    point, from: source, interpolation: .bilinear, inverse: inverse) { x, y in
                        Exact16ResamplingReference.associated(raster.exact16Pixel(at: .init(x: x, y: y)) ?? .zero)
                    })
                let actual = try #require(output.exact16Pixel(at: point))
                for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1, "\(point), channel \(c)") }
                let gray = Exact16ResamplingReference.sample(point, from: wordRect, interpolation: .bilinear, inverse: inverse) { x, y in
                    SIMD4(Double(mask.code(atDocument: .init(x: x, y: y))) / 65535, 0, 0, 1)
                }
                let maskCode = Exact16ResamplingReference.code(gray.x + 37.0 / 255 * (1 - gray.w))
                #expect(abs(Int(outputMask.code(atDocument: point)) - Int(maskCode)) <= 1, "\(point)")
            }
        }
        #expect(output.exact16Pixel(at: .init(x: target.width, y: 3)) == .zero)
        let coord = TileCoord(x: 0, y: 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === raster.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === output.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == outputMask.wordBuffer)
    }
}
