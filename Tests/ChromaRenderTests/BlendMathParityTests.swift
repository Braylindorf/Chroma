import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaRender

@Test func blendModeFormulaEdges() {
    let black = SIMD3<Float>.zero
    let white = SIMD3<Float>(repeating: 1)
    #expect(BlendMath.blendColor(black, white, .colorDodge) == black)
    #expect(BlendMath.blendColor(white, black, .colorBurn) == white)
    #expect(BlendMath.blendColor(SIMD3(repeating: 0.0625), white, .softLight) == SIMD3(repeating: 0.25))
    #expect(BlendMath.blendColor(SIMD3(0.25, 0.5, 0.75), SIMD3(0.75, 0.5, 0.25), .hardMix) == white)
    #expect(BlendMath.blendColor(SIMD3(0, 1, 0), SIMD3(1, 0, 1), .darkerColor) == SIMD3(1, 0, 1))
    let b = SIMD3<Float>(0.2, 0.7, 0.4), s = SIMD3<Float>(0.9, 0.2, 0.15)
    let weights = SIMD3<Float>(0.3, 0.59, 0.11)
    let color = BlendMath.blendColor(b, s, .color)
    #expect(abs(simd_dot(color, weights) - simd_dot(b, weights)) < 0.00001)
    let source = SIMD4<Float>(0.25, 0.125, 0, 0.5)
    #expect(BlendMath.composite(src: source, dst: .zero, mode: .dissolve, opacity: 0.5, dissolveNoise: 0.25) == .zero)
    #expect(BlendMath.composite(src: source, dst: .zero, mode: .dissolve, opacity: 0.5, dissolveNoise: 0.24)
        == SIMD4(0.5, 0.25, 0, 1))
}

@Test func softLightCurveAroundZero() {
    let backdrop = SIMD3<Float>(-0.25, 0, 1.0 / 1024)
    #expect(BlendMath.blendColor(backdrop, SIMD3(repeating: 0.25), .softLight)
        == SIMD3(-0.09375, 0, 1025.0 / 2_097_152))
    #expect(BlendMath.blendColor(backdrop, SIMD3(repeating: 0.5), .softLight) == backdrop)
    #expect(BlendMath.blendColor(backdrop, SIMD3(repeating: 0.75), .softLight)
        == SIMD3(-0.125, 0, 33.0 / 2048))
}

@Test(arguments: [BlendMode.hue, .saturation, .color, .luminosity])
func nonseparableBlendKeepsExtendedRGBInGamut(_ mode: BlendMode) throws {
    let levels: [Float] = [-1, -4, -0.25, Float(0).nextDown, 0, Float(0).nextUp,
                           0.25, 0.5, Float(1).nextDown, 1, Float(1).nextUp, 2, 4, 8,
                           -Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude]
    let colors = levels.flatMap { level in
        [SIMD3(repeating: level), SIMD3(level, 0.25, 0.5), SIMD3(0.5, level, 0.25), SIMD3(0.25, 0.5, level)]
    }
    for backdrop in colors {
        for source in colors {
            let result = BlendMath.blendColor(backdrop, source, mode)
            let isFinite = (0..<3).allSatisfy { result[$0].isFinite }
            try #require(isFinite, "\(mode) produced \(result) from \(backdrop) and \(source)")
            // The legacy formula can round a bounded input just outside the gamut.
            if [backdrop, source].contains(where: { simd_reduce_min($0) < 0 || simd_reduce_max($0) > 1 }) {
                try #require(simd_reduce_min(result) >= 0 && simd_reduce_max(result) <= 1,
                             "\(mode) produced \(result) from \(backdrop) and \(source)")
            }
        }
    }
}

@Test func nonseparableBlendClipsTargetLuminanceToEndpoints() {
    let black = SIMD3<Float>.zero
    let white = SIMD3<Float>(repeating: 1)
    let belowBlack = SIMD3<Float>(repeating: -1)
    let aboveWhite = SIMD3<Float>(repeating: 2)
    for mode in [BlendMode.hue, .saturation, .color] {
        #expect(BlendMath.blendColor(belowBlack, black, mode) == black)
        #expect(BlendMath.blendColor(aboveWhite, black, mode) == white)
    }
    #expect(BlendMath.blendColor(black, belowBlack, .luminosity) == black)
    #expect(BlendMath.blendColor(black, aboveWhite, .luminosity) == white)
}

@Test func nonseparableBlendPreservesBoundedRGBBits() {
    let modes: [BlendMode] = [.hue, .saturation, .color, .luminosity]
    let fixtures: [(SIMD3<Float>, SIMD3<Float>, [SIMD3<UInt32>])] = [
        (SIMD3(0, 0.25, 0.5), SIMD3(0.25, 0.5, 0.5), [
            SIMD3(0xb2800000, 0x3e941d41, 0x3e941d41), SIMD3(0x3dcf5c28, 0x3e67ae14, 0x3eb3d70a),
            SIMD3(0x3ce147a0, 0x3e8e147a, 0x3e8e147a), SIMD3(0x3e63d70c, 0x3ef1eb86, 0x3f38f5c3),
        ]),
        (SIMD3(0.2, 0.7, 0.4), SIMD3(0.9, 0.2, 0.15), [
            SIMD3(0x3f58ead6, 0x3ec2e6bc, 0x3eb1d5ab), SIMD3(0x3d29fbe0, 0x3f4a9fbe, 0x3eaed916),
            SIMD3(0x3f800000, 0x3ea2a42e, 0x3e89afe9), SIMD3(0x3db3333a, 0x3f166667, 0x3e933335),
        ]),
        (SIMD3(0, 1, 0), SIMD3(1, 0, 1), [
            SIMD3(0x3f800000, 0x3e9c340f, 0x3f800000), SIMD3(0, 0x3f800000, 0),
            SIMD3(0x3f800000, 0x3e9c340f, 0x3f800000), SIMD3(0, 0x3f31e5f8, 0),
        ]),
        (SIMD3(0.9, 0.99, 0.95), SIMD3(0, 0.3, 1), [
            SIMD3(0x3f7122ae, 0x3f759847, 0x3f800000), SIMD3(0x3f619f56, 0x3f800000, 0x3f727fb4),
            SIMD3(0x3f7122af, 0x3f759847, 0x3f800000), SIMD3(0x3e69e1b0, 0x3ea30554, 0x3e8e8a72),
        ]),
    ]
    for (backdrop, source, expected) in fixtures {
        for (mode, bits) in zip(modes, expected) {
            let result = BlendMath.blendColor(backdrop, source, mode)
            #expect(SIMD3(result.x.bitPattern, result.y.bitPattern, result.z.bitPattern) == bits, "\(mode)")
        }
    }
}

@Test func divideClipsNegativeOverflow() {
    let source = SIMD3<Float>(repeating: .leastNormalMagnitude)
    let backdrop = SIMD3<Float>(-8, -0.25, 0.5)
    #expect(BlendMath.blendColor(backdrop, source, .divide)
        == SIMD3(-Float.greatestFiniteMagnitude, -0.25 / Float.leastNormalMagnitude, 1))
}

@Test(arguments: BlendMode.allCases)
func blendModeMatchesMetal(_ mode: BlendMode) throws {
    let size = IntSize(width: 43, height: 29)
    var source = PixelBuffer(size: size)
    var backdrop = PixelBuffer(size: size)
    var rng: UInt64 = 0x0a319a04b414
    func random() -> Float {
        rng = rng &* 6364136223846793005 &+ 1
        return Float(rng >> 40) / 16_777_216
    }
    func color(_ index: Int) -> SIMD4<Float> {
        let a: Float = index.isMultiple(of: 11) ? 0 : index.isMultiple(of: 7) ? 1 : random()
        let r: Float = index.isMultiple(of: 13) ? 1 : random()
        let b: Float = index.isMultiple(of: 3) ? 0 : random()
        return SIMD4(r * a, random() * a, b * a, a)
    }
    for y in 0..<size.height {
        for x in 0..<size.width {
            let i = y * size.width + x
            source.setPixel(x, y, color(i))
            backdrop.setPixel(x, y, color(i + 37))
        }
    }
    let bg = Layer.pixels("Backdrop", buffer: backdrop)
    var fg = Layer.pixels("Source", buffer: source)
    fg.id = LayerID(raw: UUID(uuid: (0x12, 0x34, 0x56, 0x78, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
    fg.blendMode = mode
    fg.opacity = 0.71
    fg.fillOpacity = 0.83
    let document = Document(size: size, layers: [bg, fg])
    let output = Compositor().flatten(document)
    try #require(output.size == size)
    var worst: Float = 0
    for y in 0..<size.height {
        for x in 0..<size.width {
            let expected = BlendMath.composite(src: source.pixel(x, y), dst: backdrop.pixel(x, y),
                mode: mode, opacity: fg.opacity, fill: fg.fillOpacity, dissolveNoise: dissolveNoise(x, y))
            worst = max(worst, simd_reduce_max(simd_abs(expected - output.pixel(x, y))))
        }
    }
    #expect(worst <= 1.0 / 255 + 0.0005, "Maximum error for \(mode): \(worst)")
}

/// The modes whose Fill weakens the source color, with the color that leaves the backdrop alone.
private let scaledFillModes: [(mode: BlendMode, neutral: Float)] = [
    (.colorBurn, 1), (.linearBurn, 1), (.colorDodge, 0), (.linearDodge, 0), (.vividLight, 0.5),
]

@Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
func fillMovesBurnAndDodgeSourcesTowardTheirNeutralColor(_ format: PixelFormat) {
    let nearWhite = SIMD4<Float>(1, 0.996, 0.99, 1), blue = SIMD4<Float>(0.004, 0.32, 0.95, 1)
    let samples: [(backdrop: SIMD4<Float>, source: SIMD4<Float>)] = [
        (nearWhite, blue), (SIMD4(0.2, 0.5, 0.8, 1), SIMD4(0.9, 0.5, 0.1, 1)),
        (SIMD4(0.7, 0.35, 0.05, 1), SIMD4(0.3, 0.75, 0.6, 1) * 0.5), (SIMD4(0.6, 0.2, 0.9, 1), .zero),
        (.zero, SIMD4(0.8, 0.4, 0.2, 1) * 0.6), (SIMD4(0.5, 0.25, 0.75, 1) * 0.4, SIMD4(0.8, 0.4, 0.2, 1) * 0.6),
    ]
    let size = IntSize(width: samples.count, height: 1)
    var lower = PixelBuffer(size: size), upper = PixelBuffer(size: size)
    for (x, sample) in samples.enumerated() {
        lower.setPixel(x, 0, sample.backdrop)
        upper.setPixel(x, 0, sample.source)
    }
    var mask = LayerMask(size: size)
    mask.buffer[1, 0] = 128
    for (mode, neutral) in scaledFillModes {
        for fill in [Float(0), 0.25, 0.5, 0.8] {
            let bottom = Layer.pixels("Backdrop", buffer: lower, format: format)
            var top = Layer.pixels("Source", buffer: upper, format: format)
            (top.blendMode, top.fillOpacity, top.opacity, top.mask) = (mode, fill, 0.75, mask)
            let document = Document(size: size, pixelFormat: format, layers: [bottom, top])
            let rendered = Compositor().flatten(document)
            let reference = CPUComposite(document)
            for x in samples.indices {
                let point = IntPoint(x: x, y: 0)
                let b = bottom.raster!.pixel(atDocument: point), s = top.raster!.pixel(atDocument: point)
                let alpha = s.w * 0.75 * (x == 1 ? 128.0 / 255 : 1)
                var expected = b
                if alpha > 0 {
                    let straight = SIMD3(s.x, s.y, s.z) / s.w
                    let under = b.w > 0 ? SIMD3(b.x, b.y, b.z) / b.w : .zero
                    let blended = BlendMath.blendColor(under, neutral + (straight - neutral) * fill, mode)
                    // Where nothing lies below, there is no color to blend with and Fill is coverage.
                    let rgb = SIMD3(b.x, b.y, b.z) * (1 - alpha) + blended * alpha * b.w + straight * alpha * fill * (1 - b.w)
                    expected = SIMD4(rgb, b.w + alpha * fill * (1 - b.w))
                }
                let label = "\(mode) at \(fill), pixel \(x)"
                #expect(simd_reduce_max(simd_abs(rendered.pixel(x, 0) - expected)) <= 1.5 / 255, "\(label) on Metal")
                #expect(simd_reduce_max(simd_abs(reference.pixel(at: point) - expected)) <= 1.5 / 255, "\(label) on the CPU")
            }
        }
    }
}

@Test func halfFilledVividLightKeepsNearWhiteHighlights() {
    let size = IntSize(width: 1, height: 1)
    let highlight = RGBA(r: 0.996, g: 0.996, b: 0.996), blue = RGBA(r: 0.002, g: 0.32, b: 0.95)
    var top = Layer(name: "Blue", content: .solidColor(blue))
    (top.blendMode, top.fillOpacity) = (.vividLight, 0.5)
    let document = Document(size: size, layers: [Layer(name: "Highlight", content: .solidColor(highlight)), top])
    let result = Compositor().flatten(document).pixel(0, 0)
    #expect(simd_reduce_min(result) >= 0.98, "\(result)")
}

@Test func scaledFillAgreesInGroupsClippingStacksAndAdjustments() {
    let size = IntSize(width: 32, height: 1)
    var ramp = PixelBuffer(size: size), paint = PixelBuffer(size: size), clipped = PixelBuffer(size: size)
    for x in 0..<size.width {
        let t = Float(x) / 31, a = Float(x % 8) / 7
        ramp.setPixel(x, 0, SIMD4(t, 1 - t, t * t, 1) * (x < 24 ? 1 : 0.5))
        paint.setPixel(x, 0, SIMD4((1 - t) * a, 0.3 * a, t * a, a))
        clipped.setPixel(x, 0, SIMD4(0.45, 0.05, 0.25, 0.5))
    }
    for (mode, _) in scaledFillModes {
        var base = Layer.pixels("Paint", buffer: paint)
        (base.blendMode, base.fillOpacity, base.opacity) = (mode, 0.4, 0.9)
        var clip = Layer.pixels("Clipped", buffer: clipped)
        clip.isClippingMask = true
        (clip.blendMode, clip.fillOpacity) = (mode, 0.7)
        var group = Layer.group("Group", children: [.pixels("Paint", buffer: paint)])
        (group.blendMode, group.fillOpacity) = (mode, 0.4)
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        (adjustment.blendMode, adjustment.fillOpacity) = (mode, 0.4)
        for upper in [[base, clip], [group], [adjustment]] {
            let document = Document(size: size, layers: [.pixels("Ramp", buffer: ramp)] + upper)
            let rendered = Compositor().flatten(document), reference = CPUComposite(document)
            let worst = (0..<size.width).map {
                simd_reduce_max(simd_abs(rendered.pixel($0, 0) - reference.pixel(at: IntPoint(x: $0, y: 0))))
            }.max() ?? 1
            #expect(worst <= 1.5 / 255, "\(mode) \(upper[0].name): \(worst)")
        }
    }
}

/// The effects take the content after Fill has faded it, whatever the blend mode.
@Test func fillFadesTheContentOfALayerWithEffects() {
    let size = IntSize(width: 2, height: 1)
    var ground = PixelBuffer(size: size)
    ground.setPixel(0, 0, SIMD4(0.8, 0.6, 0.4, 1))
    var style = LayerStyle(), overlay = ColorOverlayEffect()
    overlay.opacity = 0 // On, and nothing to see.
    style.colorOverlay = overlay
    for (mode, _) in scaledFillModes {
        var top = Layer(name: "Styled", content: .solidColor(RGBA(r: 0.3, g: 0.7, b: 0.5)))
        (top.blendMode, top.fillOpacity, top.style) = (mode, 0.4, style)
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [.pixels("Ground", buffer: ground), top])
        let rendered = Compositor().flatten(document), reference = CPUComposite(document)
        for x in 0..<size.width {
            let shown = rendered.pixel(x, 0), color = reference.pixel(at: IntPoint(x: x, y: 0))
            #expect(simd_reduce_max(simd_abs(shown - color)) <= 1.5 / 255, "\(mode), pixel \(x): \(color) for \(shown)")
        }
    }
}

@Test func fillStillFadesTheOtherModes() {
    let backdrop = SIMD4<Float>(0.2, 0.7, 0.4, 1), source = SIMD4<Float>(0.9, 0.2, 0.15, 1)
    let scaled = Set(scaledFillModes.map(\.mode))
    for mode in BlendMode.allCases where !scaled.contains(mode) {
        #expect(BlendMath.composite(src: source, dst: backdrop, mode: mode, opacity: 0.5, fill: 0.5, dissolveNoise: 0.3)
            == BlendMath.composite(src: source, dst: backdrop, mode: mode, opacity: 0.25, dissolveNoise: 0.3), "\(mode)")
    }
}

private func dissolveNoise(_ x: Int, _ y: Int) -> Float {
    var h = UInt32(x) &* 0x9e3779b9 ^ UInt32(y) &* 0x85ebca6b ^ 0x12345678
    h ^= h >> 16
    h = h &* 0x7feb352d
    h ^= h >> 15
    h = h &* 0x846ca68b
    h ^= h >> 16
    return Float(h >> 8) / 16_777_216
}
