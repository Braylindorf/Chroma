import ChromaCore
import Testing
@testable import ChromaRender

@Suite struct PassThroughBaseTests {
    private let size = IntSize(width: 4, height: 1)

    private func pixels(_ color: RGBA, _ columns: Range<Int>) -> Layer {
        var buffer = PixelBuffer(size: size)
        for x in columns { buffer.setPixel(x, 0, color.premultiplied) }
        return .pixels("Paint", buffer: buffer)
    }

    private func check(_ document: Document, _ expected: [SIMD4<Float>]) {
        let gpu = Compositor().flatten(document), cpu = CPUComposite(document)
        for (x, color) in expected.enumerated() {
            expectPixel(gpu.pixel(x, 0), color)
            expectPixel(cpu.pixel(at: .init(x: x, y: 0)), color)
        }
    }

    /// On white, Exclusion turns red into cyan, which wins Lighter Color against green.
    /// On transparency the same red stays red and loses the comparison.
    @Test func aClippedLayerSeesTheChildBlendedWithTheBackdrop() throws {
        let ground = pixels(.white, 0..<2)
        var child = pixels(RGBA(r: 1, g: 0, b: 0), 1..<4)
        child.blendMode = .exclusion
        let group = Layer.group("Group", children: [child])
        var clip = pixels(RGBA(r: 0, g: 1, b: 0), 0..<3)
        clip.isClippingMask = true
        clip.blendMode = .lighterColor
        var document = Document(size: size, layers: [ground, group, clip])
        let cyan = SIMD4<Float>(0, 1, 1, 1), red = SIMD4<Float>(1, 0, 0, 1)
        check(document, [.one, cyan, SIMD4(0, 1, 0, 1), red])

        var invert = Layer(name: "Invert", content: .adjustment(.invert))
        invert.isClippingMask = true
        document.layers[2] = invert
        check(try #require(document.inputOfAdjustment(invert.id)), [.zero, cyan, red, red])
    }

    /// The group's own alpha controls a clipping stack even when the only clip has no pixels.
    @Test func anEmptyClipKeepsTheBackdropOutOfAdjustmentsButInBlendModes() throws {
        let gray = RGBA(r: 0.5, g: 0.5, b: 0.5)
        let ground = pixels(gray, 0..<4)
        var clip = pixels(.white, 0..<0)
        clip.isClippingMask = true
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        var child = pixels(RGBA(r: 0.25, g: 0, b: 0), 1..<3)
        child.blendMode = .linearDodge
        let group = Layer.group("Group", children: [child, invert])
        let document = Document(size: size, layers: [ground, group, clip])
        let red = SIMD4<Float>(0.75, 0.5, 0.5, 1), adjusted = SIMD4<Float>(0.25, 0.5, 0.5, 1)
        check(try #require(document.inputOfAdjustment(invert.id)), [.zero, red, red, .zero])
        check(document, [gray.premultiplied, adjusted, adjusted, gray.premultiplied])
    }

    @Test func theBaseGradientOverlayFollowsItsClippedColors() {
        var base = pixels(.black, 1..<3)
        var gradient = GradientOverlayEffect()
        gradient.opacity = 0.5
        gradient.angle = 0
        gradient.gradient = .twoColor(.white, RGBA(r: 1, g: 1, b: 1, a: 0))
        base.style = LayerStyle()
        base.style?.gradientOverlay = gradient
        var clip = pixels(RGBA(r: 1, g: 0, b: 0), 0..<4)
        clip.isClippingMask = true
        let document = Document(size: size, layers: [base, clip])
        check(document, [.zero, SIMD4(1, 0.375, 0.375, 1), SIMD4(1, 0.125, 0.125, 1), .zero])
    }
}
