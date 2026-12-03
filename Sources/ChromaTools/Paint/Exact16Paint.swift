import ChromaCore
import simd

/// Composites from straight native words and quantizes only the result. The baseline is
/// independent of the mutable preview, including when a later dab returns to that baseline.
struct Exact16Paint: Sendable {
    let source: SIMD4<Float>
    let mode: BlendMode
    let preserveTransparency: Bool
    let gray: GrayWorkingSpace?

    @inline(__always)
    func pixel(over original: SIMD4<UInt16>, coverage: Float, noise: Float) -> SIMD4<UInt16> {
        let strength = source.w * clamp(coverage, 0, 1)
        guard strength > 0, !preserveTransparency || original.w != 0 else { return original }
        if mode == .dissolve, strength < 1, noise >= strength { return original }
        let straight = SIMD4<Float>(original) / 65535
        let alpha = preserveTransparency ? 1 : straight.w
        let backdrop = SIMD4(straight.x * alpha, straight.y * alpha, straight.z * alpha, alpha)
        let result = BlendMath.composite(src: source, dst: backdrop, mode: mode,
                                         opacity: coverage, dissolveNoise: noise)
        guard result.w > 0 else { return original }
        let rgb = result / result.w
        let color = gray?.constrain(RGBA(r: rgb.x, g: rgb.y, b: rgb.z)).simd ?? rgb
        var words = Exact16.quantize(SIMD4(color.x, color.y, color.z, result.w))
        if preserveTransparency { words.w = original.w }
        return words
    }
}
