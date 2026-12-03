import ChromaCore
import ChromaRender
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16EffectLayerTests {
    @Test(arguments: [PixelFormat.rgba16u, .rgba16f])
    func createsFillAndAdjustmentAndCompositesWordMasks(format: PixelFormat) throws {
        let size = IntSize(width: 550, height: 7)
        let point = IntPoint(x: 13, y: 3)
        let hidden = IntPoint(x: 14, y: 3)
        let distant = IntPoint(x: 300, y: 3)
        let words = SIMD4<UInt16>(51037, 25033, 3187, 3)
        let hiddenWords = SIMD4<UInt16>(60001, 41939, 43229, 0)
        var base = RasterContent(format: .rgba16u)
        for p in [point, hidden, distant] {
            base.editExact16(in: one(p)) { _, _ in p == hidden ? hiddenWords : words }
        }
        let layer = Layer(name: "Exact", content: .pixels(base))
        let document = Document(size: size, pixelFormat: format, layers: [layer])
        let session = EditorSession(document: document, name: "Effects", app: AppModel())
        #expect(session.inkReason(.adjustmentLayer) == nil)

        let fill = RGBA(r: 0.35313, g: 0.81317, b: 0.65991, a: 0.59131)
        session.addSolidColorLayer(fill)
        let fillID = try #require(session.document.activeLayerID)
        #expect(session.document.layer(fillID)?.mask?.is16Bit == true)
        session.addAdjustmentLayer(.invert)
        let adjustID = try #require(session.document.activeLayerID)
        #expect(session.document.layer(adjustID)?.mask?.is16Bit == true)
        let fillMask = 35771.0 / 65535, adjustMask = 51241.0 / 65535
        session.perform("Set Masks") { doc in
            for (id, code): (LayerID, UInt16) in [(fillID, 35771), (adjustID, 51241)] {
                doc.updateLayer(id) { layer in
                    var mask = LayerMask(size: .zero, origin: point)
                    mask.setWordBuffer(GrayMask16(size: one(point).size, data: [code]))
                    layer.mask = mask
                }
            }
        }
        let low = SIMD4<Double>(words) / 65535
        let c = SIMD4<Double>(fill.simd)
        let front = c.w * fillMask
        let back = low.w * (1 - front)
        let alpha = front + back
        let blended = (c * front + low * back) / alpha
        let adjusted = blended + (1 - 2 * blended) * adjustMask
        let expected = SIMD4(adjusted.x, adjusted.y, adjusted.z, alpha)
        let compositor = Compositor()
        let result = try compositor.rasterizingExact16(session.document)
        assertCodes(try #require(result.exact16Pixel(at: point)), expected)
        session.undo()
        session.undo()
        #expect(session.document.layer(adjustID) == nil)
        session.redo()
        session.redo()
        assertCodes(try #require(compositor.rasterizingExact16(session.document).exact16Pixel(at: point)), expected)

        let untouched = try #require(session.document.layer(layer.id)?.raster)
        #expect(untouched.exact16Pixel(at: hidden) == hiddenWords)
        #expect(untouched.exact16Pixel(at: point) == words)
        for (coord, tile) in base.surface.tiles {
            #expect(untouched.surface.tiles[coord]?.storage === tile.storage)
            #expect(untouched.surface.tiles[coord]?.version == tile.version)
        }
    }

    @Test func layerCreationDrainsReleasedPaintAndPropertiesCanRevert() throws {
        let size = IntSize(width: 1500, height: 800)
        let layer = Layer.pixels("Exact", format: .rgba16u)
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, layers: [layer]),
                                    name: "Pending paint", app: AppModel())
        var settings = BrushSettings()
        settings.diameter = 16
        settings.hardness = 1
        settings.opacity = 1
        settings.flow = 1
        settings.pressureControlsOpacity = false
        settings.pressureControlsSize = false
        session.options.paint.brush = settings
        session.foregroundColor = .white
        session.setActiveTool(.brush)
        let event = ToolEvent(location: CGPoint(x: 10.5, y: 15.5))
        let tool = session.activeTool
        tool.mouseDown(event, session)
        tool.mouseUp(event, session)
        try #require(tool.hasPendingState)
        session.addAdjustmentLayer(.invert)
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 3)
        let id = try #require(session.document.activeLayerID)
        let compositor = Compositor()
        #expect(try compositor.meanCompositeColor(session.document, in: one(event.pixel)) == .black)
        session.updateAdjustment(id, .brightnessContrast(.init()), commit: false)
        #expect(try compositor.meanCompositeColor(session.document, in: one(event.pixel)) == .white)
        session.revert()
        #expect(try compositor.meanCompositeColor(session.document, in: one(event.pixel)) == .black)
        session.undo()
        #expect(session.document.layer(layer.id)?.raster?.exact16Pixel(at: event.pixel) == SIMD4(repeating: .max))
    }

    private func one(_ p: IntPoint) -> IntRect { IntRect(origin: p, size: IntSize(width: 1, height: 1)) }

    private func assertCodes(_ actual: SIMD4<UInt16>, _ expected: SIMD4<Double>) {
        for channel in 0..<4 {
            #expect(abs(Int(actual[channel]) - Int((expected[channel] * 65535).rounded())) <= 1)
        }
    }
}
