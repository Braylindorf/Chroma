import ChromaCore
import CoreGraphics
import Testing

@Suite struct MergeBackdropTests {
    @Test func emptyCachedShapeCanSupplyTheBackdropForAShadow() throws {
        let size = IntSize(width: 32, height: 32)
        let corners = [CGPoint.zero, CGPoint(x: 32, y: 0), CGPoint(x: 32, y: 32), CGPoint(x: 0, y: 32)]
        let rect = Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)
        var ground = Layer.pixels("Shape")
        let shape = try #require(VectorMask(path: VectorPath(name: "Shape", subpaths: [rect])))
        ground.effectShapeMask = shape
        ground.style = LayerStyle()
        ground.style?.gradientOverlay = GradientOverlayEffect()
        let blank = Layer.pixels("Blank")
        var upper = Layer.pixels("Subject", buffer: PixelBuffer(width: 8, height: 8, fill: .white))
        upper.style = LayerStyle()
        upper.style?.dropShadow = DropShadowEffect()
        upper.style?.dropShadow?.color = RGBA(r: 0, g: 0, b: 1)
        var document = Document(size: size, layers: [ground, blank, upper])
        let point = IntPoint(x: 16, y: 16)
        #expect(CPUComposite(document).pixel(at: point).w == 1)
        #expect(document.layerLosingEffectBackdrop(in: document.layers[1...], besides: upper.id) == upper.name)

        document.layers[0].effectShapeMask = nil
        #expect(CPUComposite(document).pixel(at: point).w == 0)
        #expect(document.layerLosingEffectBackdrop(in: document.layers[1...], besides: upper.id) == nil)
    }
}
