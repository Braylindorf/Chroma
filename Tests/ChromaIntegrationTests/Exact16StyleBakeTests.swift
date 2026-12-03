import ChromaCore
import ChromaRender
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16StyleBakeTests {
    @Test func styleEditAndBakeUseNativeSamplesAndRetainHiddenWords() throws {
        let point = IntPoint(x: -3, y: 6)
        let hidden = IntPoint(x: 283, y: 16)
        let source = SIMD4<UInt16>(59273, 25117, 13913, 157)
        let tucked = SIMD4<UInt16>(30971, 319, 63133, 0)
        var raster = RasterContent(format: .rgba16u)
        let unit = IntSize(width: 1, height: 1)
        raster.editExact16(in: IntRect(origin: point, size: unit)) { _, _ in source }
        raster.editExact16(in: IntRect(origin: hidden, size: unit)) { _, _ in tucked }
        var layer = Layer(name: "Style", content: .pixels(raster))
        let code: UInt16 = 59127
        var mask = LayerMask(size: .zero, origin: point)
        mask.setWordBuffer(GrayMask16(size: unit, data: [code]))
        layer.mask = mask
        layer.opacity = 0.71389
        let session = EditorSession(document: Document(size: .init(width: 300, height: 22), pixelFormat: .rgba16f,
                                                        layers: [layer]), name: "Exact Style", app: AppModel())
        var effects = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.distance = 0
        shadow.size = 0
        shadow.layerKnocksOut = false
        shadow.blendMode = .normal
        shadow.opacity = 0.75387
        shadow.color = RGBA(r: 0.33119, g: 0.83671, b: 0.19513, a: 0.69273)
        effects.dropShadow = shadow
        #expect(session.inkReason(.layerEffects) == nil)
        session.setLayerStyle(layer.id, effects, commit: "Shadow")
        #expect(session.document.activeLayer?.style == effects)
        let unchanged = try #require(session.document.activeLayer?.raster)
        #expect(unchanged.surface.tiles[.init(x: -1, y: 0)]?.storage === raster.surface.tiles[.init(x: -1, y: 0)]?.storage)
        #expect(session.availability.rasterize == nil)
        session.rasterizeLayer(layer.id)
        let baked = try #require(session.document.activeLayer?.raster)
        #expect(session.document.activeLayer?.style == nil)
        #expect(session.document.activeLayer?.mask == nil)
        let base = Exact16ResamplingReference.associated(source)
        let a = Double(shadow.opacity) * Double(shadow.color.a) * base.w
        let shade = SIMD4(Double(shadow.color.r) * a, Double(shadow.color.g) * a, Double(shadow.color.b) * a, a)
        let factor = Double(layer.opacity) * Double(code) / 65535
        let expected = Exact16ResamplingReference.encoded((base + shade * (1 - base.w)) * factor)
        let actual = try #require(baked.exact16Pixel(at: point))
        for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1) }
        #expect(baked.exact16Pixel(at: hidden) == tucked)
        #expect(baked.surface.tiles[.init(x: 1, y: 0)]?.storage === raster.surface.tiles[.init(x: 1, y: 0)]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.style == effects)
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: -1, y: 0)]?.storage ===
                baked.surface.tiles[.init(x: -1, y: 0)]?.storage)
        session.undo()
        shadow.blendMode = .multiply
        effects.dropShadow = shadow
        session.setLayerStyle(layer.id, effects, commit: "Multiply Shadow")
        session.perform("Set Layer Blend") {
            $0.updateLayer(layer.id) { $0.blendMode = .screen; $0.isClippingMask = true }
        }
        let entry = session.history.current.id
        #expect(session.availability.rasterize == nil)
        session.rasterizeLayer(layer.id)
        #expect(session.history.current.id != entry)
        #expect(session.document.activeLayer?.blendMode == .screen)
        #expect(session.document.activeLayer?.isClippingMask == true)
        let multiplied = try #require(session.document.activeLayer?.raster?.exact16Pixel(at: point))
        // The shadow sees transparency in isolation. Multiply leaves its unbacked color intact.
        for c in 0..<4 { #expect(abs(Int(multiplied[c]) - Int(expected[c])) <= 1) }
        session.undo()
        #expect(session.document.activeLayer?.style == effects)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == multiplied)
    }

    @Test func documentAlignedGradientKeepsTheDocumentSpanInPartialCompositesAndBakes() throws {
        let size = IntSize(width: 96, height: 40)
        let area = IntRect(x: 50, y: 12, width: 20, height: 9)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: area) { _, _ in SIMD4(1203, 40021, 65535, 65535) }
        var layer = Layer(name: "Gradient", content: .pixels(raster))
        var effects = LayerStyle()
        var overlay = GradientOverlayEffect()
        overlay.alignWithLayer = false
        overlay.angle = 0
        effects.gradientOverlay = overlay
        layer.style = effects
        let document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        let session = EditorSession(document: document, name: "Aligned Gradient", app: AppModel())
        let whole = try session.compositor.rasterizingExact16(document)
        let left = try #require(whole.exact16Pixel(at: area.origin))
        let right = try #require(whole.exact16Pixel(at: IntPoint(x: area.maxX - 1, y: area.y)))
        // Spanning the document, the 20 pixel layer sees about a fifth of the ramp.
        #expect(abs(Int(right.x) - Int(left.x)) < 30000)
        #expect(right.x != left.x)

        let part = IntRect(x: 54, y: 13, width: 7, height: 5)
        let sampled = try session.compositor.rasterizingExact16(document, region: part)
        let baked = try session.compositor.bakingExactStyle(for: layer, in: document)
        for y in part.y..<part.maxY {
            for x in part.x..<part.maxX {
                let point = IntPoint(x: x, y: y)
                #expect(sampled.exact16Pixel(at: point) == whole.exact16Pixel(at: point))
                #expect(baked.exact16Pixel(at: point) == whole.exact16Pixel(at: point))
            }
        }

        var outside = layer
        var moved = RasterContent(format: .rgba16u)
        moved.editExact16(in: area.offset(by: IntPoint(x: 40, y: 0))) { _, _ in SIMD4(1203, 40021, 65535, 65535) }
        outside.content = .pixels(moved)
        var wider = document
        wider.layers = [outside]
        let movedBake = try session.compositor.bakingExactStyle(for: outside, in: wider)
        let visible = try session.compositor.rasterizingExact16(wider)
        for x in 90..<110 {
            let point = IntPoint(x: x, y: area.y)
            let actual = try #require(movedBake.exact16Pixel(at: point))
            if x < size.width { #expect(actual == visible.exact16Pixel(at: point)) }
            else { #expect(actual.w == 65535) }
        }
        let edge = try #require(movedBake.exact16Pixel(at: IntPoint(x: 109, y: area.y)))
        #expect(edge.x == edge.y && edge.y == edge.z)
        #expect(edge.x == 0 || edge.x == 65535)
    }
}
