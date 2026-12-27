import ChromaCore
import Metal
import simd
import Testing
@testable import ChromaRender

private func solid(_ name: String, _ color: RGBA) -> Layer {
    Layer(name: name, content: .solidColor(color))
}

func expectPixel(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>, tolerance: Float = 0.002,
                 sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(simd_reduce_max(simd_abs(actual - expected)) <= tolerance,
            "Expected \(expected), got \(actual)", sourceLocation: sourceLocation)
}

@Test func groupIsolationPassThroughAndMaskOrigin() {
    let size = IntSize(width: 4, height: 1)
    let bg = RGBA(r: 0.6, g: 0.4, b: 0.2)
    let fg = RGBA(r: 0.1, g: 0.7, b: 0.8, a: 0.8)
    var child = solid("Inside", fg)
    child.blendMode = .multiply
    var group = Layer.group("Group", children: [child])
    group.opacity = 0.2
    var mask = LayerMask(size: IntSize(width: 2, height: 1), fill: 64, origin: IntPoint(x: 1, y: 0))
    mask.buffer[0, 0] = 255
    mask.buffer[1, 0] = 0
    mask.touch()
    group.mask = mask
    var document = Document(size: size, layers: [solid("Outside", bg), group])
    let compositor = Compositor()
    let passed = compositor.flatten(document)
    let full = BlendMath.composite(src: fg.premultiplied, dst: bg.premultiplied, mode: .multiply)
    let weights: [Float] = [64.0 / 255, 1, 0, 64.0 / 255]
    for (x, weight) in weights.enumerated() {
        expectPixel(passed.pixel(x, 0), bg.premultiplied + (full - bg.premultiplied) * (0.2 * weight))
    }

    document.updateLayer(group.id) { $0.blendMode = .normal; $0.opacity = 0.4; $0.fillOpacity = 0.5 }
    let isolated = compositor.flatten(document)
    for (x, weight) in weights.enumerated() {
        expectPixel(isolated.pixel(x, 0), BlendMath.composite(src: fg.premultiplied, dst: bg.premultiplied,
                                                            mode: .normal, opacity: 0.2 * weight))
    }

    document.updateLayer(group.id) { $0.mask?.isEnabled = false }
    let disabled = compositor.flatten(document)
    expectPixel(disabled.pixel(2, 0), BlendMath.composite(src: fg.premultiplied, dst: bg.premultiplied,
                                                         mode: .normal, opacity: 0.2))
}

@Test func clippingUsesBaseCoverageBlendAndVisibility() {
    let size = IntSize(width: 4, height: 1)
    let bg = RGBA(r: 0.62, g: 0.51, b: 0.37)
    let baseColor = RGBA(r: 0.18, g: 0.49, b: 0.75)
    let clipColor = RGBA(r: 0.83, g: 0.36, b: 0.12, a: 0.75)
    var coverage = PixelBuffer(size: size)
    let alpha: [Float] = [0, 0.35, 0.7, 1]
    for (x, a) in alpha.enumerated() { coverage.setPixel(x, 0, baseColor.premultiplied * a) }
    var base = Layer.pixels("Base", buffer: coverage)
    base.opacity = 0.55
    base.fillOpacity = 0.8
    base.blendMode = .multiply
    base.mask = LayerMask(size: IntSize(width: 1, height: 1), fill: 255, origin: IntPoint(x: 2, y: 0))
    base.mask?.buffer[0, 0] = 128
    base.mask?.touch()

    var clip = solid("Clip", clipColor)
    clip.isClippingMask = true
    clip.blendMode = .screen
    var second = Layer.pixels("Second clip", buffer: PixelBuffer(width: 1, height: 1, fill: .white),
                             at: IntPoint(x: 3, y: 0))
    second.isClippingMask = true
    second.opacity = 0.3
    var document = Document(size: size, layers: [solid("Backdrop", bg), base, clip, second])

    let compositor = Compositor()
    let result = compositor.flatten(document)
    for (x, a) in alpha.enumerated() {
        var color = BlendMath.composite(src: clipColor.premultiplied, dst: baseColor.premultiplied, mode: .screen)
        if x == 3 { color = BlendMath.composite(src: RGBA.white.premultiplied, dst: color, mode: .normal, opacity: 0.3) }
        let maskWeight: Float = x == 2 ? 128.0 / 255 : 1
        expectPixel(result.pixel(x, 0), BlendMath.composite(src: color * a, dst: bg.premultiplied,
            mode: .multiply, opacity: 0.55 * 0.8 * maskWeight))
    }

    document.updateLayer(base.id) { $0.isVisible = false }
    let hidden = compositor.flatten(document)
    for x in 0..<size.width { expectPixel(hidden.pixel(x, 0), bg.premultiplied) }
}

@Test func adjustmentMixesInItsGroupScope() throws {
    let size = IntSize(width: 2, height: 1)
    let bg = RGBA(r: 0.25, g: 0.4, b: 0.8)
    let fg = RGBA(r: 0.72, g: 0.3, b: 0.12, a: 0.6)
    let background = solid("Outside", bg)
    let source = Layer.pixels("Inside", buffer: PixelBuffer(width: 1, height: 1, fill: fg))
    var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
    adjustment.opacity = 0.5
    adjustment.fillOpacity = 0.75
    adjustment.mask = LayerMask(size: IntSize(width: 1, height: 1), fill: 128)
    adjustment.mask?.defaultValue = 0
    let filtered = Layer.group("Filtered", children: [source, adjustment])

    let context = MetalContext.shared
    func gpuAdjustment(_ color: SIMD4<Float>) throws -> SIMD4<Float> {
        var pixels = PixelBuffer(width: 1, height: 1)
        pixels.setPixel(0, 0, color)
        let input = try context.makeTexture(pixels)
        let output = try context.makeTexture(width: 1, height: 1)
        let command = try #require(context.queue.makeCommandBuffer())
        try AdjustmentGPU(context: context).encode(.invert, input: input, output: output, commandBuffer: command)
        command.commit()
        command.waitUntilCompleted()
        try #require(command.status == .completed)
        return context.readback(output).pixel(0, 0)
    }

    let compositor = Compositor(context: context)
    var document = Document(size: size, layers: [background, filtered])
    let p = BlendMath.composite(src: fg.premultiplied, dst: bg.premultiplied, mode: .normal)
    let weight: Float = 0.5 * 0.75 * (128.0 / 255)
    let passThrough = compositor.flatten(document)
    expectPixel(passThrough.pixel(0, 0), p + (try gpuAdjustment(p) - p) * weight)
    expectPixel(passThrough.pixel(1, 0), bg.premultiplied)

    document.updateLayer(filtered.id) { $0.blendMode = .normal }
    let isolated = compositor.flatten(document)
    let raw = fg.premultiplied
    let filteredPixel = raw + (try gpuAdjustment(raw) - raw) * weight
    expectPixel(isolated.pixel(0, 0), BlendMath.composite(src: filteredPixel, dst: bg.premultiplied, mode: .normal))
    expectPixel(isolated.pixel(1, 0), bg.premultiplied)
}

@Test func flattenSubsetIncludesGroupDescendantsAndRespectsHiddenAncestors() {
    let size = IntSize(width: 1, height: 1)
    let fill = solid("Fill", RGBA(white: 0.82, a: 0.7))
    let neighbor = solid("Neighbor", RGBA(r: 1, g: 0, b: 0))
    var parent = Layer.group("Parent", children: [fill])
    parent.opacity = 0.5
    var document = Document(size: size, layers: [neighbor, parent])
    let compositor = Compositor()
    let selectedGroup = compositor.flatten(document, only: [parent.id])
    let selectedChild = compositor.flatten(document, only: [fill.id])
    expectPixel(selectedGroup.pixel(0, 0), RGBA(white: 0.82, a: 0.35).premultiplied)
    expectPixel(selectedChild.pixel(0, 0), RGBA(white: 0.82, a: 0.7).premultiplied)
    #expect(compositor.flatten(document, only: []).pixel(0, 0) == .zero)
    document.updateLayer(parent.id) { $0.isVisible = false }
    #expect(compositor.flatten(document, only: [fill.id]).pixel(0, 0) == .zero)
    expectPixel(compositor.flatten(document).pixel(0, 0), SIMD4(1, 0, 0, 1))
}
