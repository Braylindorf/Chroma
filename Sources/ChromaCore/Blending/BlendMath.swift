// Keep these formulas in sync with CompositorShaders.
import simd

/// Gamma-encoded per-pixel blending for paint tools and the Metal compositor's CPU reference.
public enum BlendMath {
    /// Returns B(backdrop, source) for straight RGB values in 0…1.
    @inline(__always)
    public static func blendColor(_ cb: SIMD3<Float>, _ cs: SIMD3<Float>, _ mode: BlendMode) -> SIMD3<Float> {
        switch mode {
        case .normal, .passThrough, .dissolve: return cs
        case .darken: return simd_min(cb, cs)
        case .multiply: return cb * cs
        case .linearBurn: return simd_max(cb + cs - 1, .zero)
        case .darkerColor: return luma(cs) < luma(cb) ? cs : cb
        case .lighten: return simd_max(cb, cs)
        case .screen: return cb + cs - cb * cs
        case .linearDodge: return simd_min(cb + cs, SIMD3(repeating: 1))
        case .lighterColor: return luma(cs) > luma(cb) ? cs : cb
        case .linearLight: return simd_clamp(cb + 2 * cs - 1, .zero, SIMD3(repeating: 1))
        case .difference: return simd_abs(cb - cs)
        case .exclusion: return cb + cs - 2 * cb * cs
        case .subtract: return simd_max(cb - cs, .zero)
        case .hue: return setLum(setSat(cs, sat(cb)), lum(cb))
        case .saturation: return setLum(setSat(cb, sat(cs)), lum(cb))
        case .color: return setLum(cs, lum(cb))
        case .luminosity: return setLum(cb, lum(cs))
        case .colorBurn, .colorDodge, .overlay, .softLight, .hardLight, .vividLight, .pinLight, .hardMix, .divide:
            return SIMD3(channel(cb.x, cs.x, mode), channel(cb.y, cs.y, mode), channel(cb.z, cs.z, mode))
        }
    }

    /// Composites premultiplied source over premultiplied backdrop with an extra source opacity.
    /// Dissolve uses a per-pixel threshold in 0…1, replacing surviving samples at full alpha.
    @inline(__always)
    public static func composite(src: SIMD4<Float>, dst: SIMD4<Float>, mode: BlendMode,
                                 opacity: Float = 1, dissolveNoise: Float = 0) -> SIMD4<Float> {
        let source = src * clamp(opacity, 0, 1)
        guard source.w > 0 else { return dst }
        if mode == .normal || mode == .passThrough { return source + dst * (1 - source.w) }
        let sourceRGB = SIMD3(source.x, source.y, source.z)
        if mode == .dissolve {
            guard source.w >= 1 || dissolveNoise < source.w else { return dst }
            return SIMD4(sourceRGB / source.w, 1)
        }
        guard dst.w > 0 else { return source }
        let backdropRGB = SIMD3(dst.x, dst.y, dst.z)
        let blended = blendColor(backdropRGB / dst.w, sourceRGB / source.w, mode)
        let rgb = sourceRGB * (1 - dst.w) + backdropRGB * (1 - source.w) + (source.w * dst.w) * blended
        return SIMD4(rgb, source.w + dst.w * (1 - source.w))
    }

    package static func dissolveSeed(_ id: LayerID) -> UInt32 {
        let bytes = id.raw.uuid
        return UInt32(bytes.0) << 24 | UInt32(bytes.1) << 16 | UInt32(bytes.2) << 8 | UInt32(bytes.3)
    }

    @inline(__always)
    static func dissolveNoise(at p: IntPoint, seed: UInt32) -> Float {
        var hash = UInt32(truncatingIfNeeded: p.x) &* 0x9e3779b9 ^ UInt32(truncatingIfNeeded: p.y) &* 0x85ebca6b ^ seed
        hash = (hash ^ (hash >> 16)) &* 0x7feb352d
        hash = (hash ^ (hash >> 15)) &* 0x846ca68b
        return Float((hash ^ (hash >> 16)) >> 8) / 16_777_216
    }

    @inline(__always)
    private static func channel(_ b: Float, _ s: Float, _ mode: BlendMode) -> Float {
        switch mode {
        case .colorBurn: return burn(b, s)
        case .colorDodge: return dodge(b, s)
        case .overlay: return hardLight(s, b)
        case .hardLight: return hardLight(b, s)
        case .softLight:
            // Clamp the square-root input while preserving the signed backdrop.
            return s <= 0.5 ? b - (1 - 2 * s) * b * (1 - b)
                            : b + (2 * s - 1) * (max(b, 0).squareRoot() - b)
        case .vividLight: return s <= 0.5 ? burn(b, 2 * s) : dodge(b, 2 * s - 1)
        case .pinLight: return s <= 0.5 ? min(b, 2 * s) : max(b, 2 * s - 1)
        case .hardMix: return b + s >= 1 ? 1 : 0
        case .divide: return s <= 0 ? 1 : min(b / s, 1)
        default: return s
        }
    }

    @inline(__always)
    private static func burn(_ b: Float, _ s: Float) -> Float {
        if b >= 1 { return 1 }
        if s <= 0 { return 0 }
        return 1 - min((1 - b) / s, 1)
    }

    @inline(__always)
    private static func dodge(_ b: Float, _ s: Float) -> Float {
        if b <= 0 { return 0 }
        if s >= 1 { return 1 }
        return min(b / (1 - s), 1)
    }

    @inline(__always)
    private static func hardLight(_ b: Float, _ s: Float) -> Float {
        s <= 0.5 ? 2 * b * s : 1 - 2 * (1 - b) * (1 - s)
    }

    @inline(__always)
    private static func luma(_ c: SIMD3<Float>) -> Float { RGBA(r: c.x, g: c.y, b: c.z).luma }

    @inline(__always)
    private static func lum(_ c: SIMD3<Float>) -> Float { simd_dot(c, SIMD3(0.3, 0.59, 0.11)) }

    @inline(__always)
    private static func sat(_ c: SIMD3<Float>) -> Float { simd_reduce_max(c) - simd_reduce_min(c) }

    @inline(__always)
    private static func setSat(_ c: SIMD3<Float>, _ value: Float) -> SIMD3<Float> {
        let lo = simd_reduce_min(c), hi = simd_reduce_max(c)
        return hi == lo ? .zero : (c - lo) * value / (hi - lo)
    }

    @inline(__always)
    private static func setLum(_ c: SIMD3<Float>, _ l: Float) -> SIMD3<Float> {
        var result = c + (l - lum(c))
        let lo = simd_reduce_min(result)
        if lo < 0 { result = l + (result - l) * l / (l - lo) }
        let hi = simd_reduce_max(result)
        if hi > 1 { result = l + (result - l) * (1 - l) / (hi - l) }
        return result
    }
}
