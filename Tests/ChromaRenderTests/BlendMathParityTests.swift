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
                mode: mode, opacity: fg.opacity * fg.fillOpacity, dissolveNoise: dissolveNoise(x, y))
            worst = max(worst, simd_reduce_max(simd_abs(expected - output.pixel(x, y))))
        }
    }
    #expect(worst <= 1.0 / 255 + 0.0005, "Maximum error for \(mode): \(worst)")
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
