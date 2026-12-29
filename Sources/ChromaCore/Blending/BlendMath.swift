// Keep these formulas in sync with CompositorShaders.
import simd

/// Gamma-encoded per-pixel blending for paint tools and the Metal compositor's CPU reference.
public enum BlendMath {
    /// Returns B(backdrop, source) for straight RGB values in 0…1.
    /// Hue, Saturation, Color and Luminosity also accept finite extended RGB.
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
        case .hue: return fitExtended(setLum(setSat(cs, sat(cb)), lum(cb)), cb, cs)
        case .saturation: return fitExtended(setLum(setSat(cb, sat(cs)), lum(cb)), cb, cs)
        case .color: return fitExtended(setLum(cs, lum(cb)), cb, cs)
        case .luminosity: return fitExtended(setLum(cb, lum(cs)), cb, cs)
        case .colorBurn, .colorDodge, .overlay, .softLight, .hardLight, .vividLight, .pinLight, .hardMix, .divide:
            return SIMD3(channel(cb.x, cs.x, mode), channel(cb.y, cs.y, mode), channel(cb.z, cs.z, mode))
        }
    }

    /// Composites premultiplied source over premultiplied backdrop with an extra source opacity. Fill is more opacity,
    /// except in the modes with a `fillNeutral` color: they blend with a weakened source at the full opacity.
    /// Dissolve uses a per-pixel threshold in 0…1, replacing surviving samples at full alpha.
    @inline(__always)
    public static func composite(src: SIMD4<Float>, dst: SIMD4<Float>, mode: BlendMode,
                                 opacity: Float = 1, fill: Float = 1, dissolveNoise: Float = 0) -> SIMD4<Float> {
        let neutral = fill < 1 ? mode.fillNeutral : nil
        let source = src * clamp(neutral == nil ? opacity * fill : opacity, 0, 1)
        guard source.w > 0 else { return dst }
        if mode == .normal || mode == .passThrough { return source + dst * (1 - source.w) }
        let sourceRGB = SIMD3(source.x, source.y, source.z)
        if mode == .dissolve {
            guard source.w >= 1 || dissolveNoise < source.w else { return dst }
            return SIMD4(sourceRGB / source.w, 1)
        }
        guard dst.w > 0 else { return neutral == nil ? source : source * max(fill, 0) }
        let backdropRGB = SIMD3(dst.x, dst.y, dst.z)
        if let neutral {
            let fill = max(fill, 0)
            let scaled = scaleFill(sourceRGB / source.w, fill, neutral: neutral)
            let blended = blendColor(backdropRGB / dst.w, scaled, mode)
            // Fill stays coverage for the part of the source with no backdrop to blend with.
            let bare = fill * (1 - dst.w)
            let rgb = sourceRGB * bare + backdropRGB * (1 - source.w) + (source.w * dst.w) * blended
            return SIMD4(rgb, source.w * bare + dst.w)
        }
        let blended = blendColor(backdropRGB / dst.w, sourceRGB / source.w, mode)
        let rgb = sourceRGB * (1 - dst.w) + backdropRGB * (1 - source.w) + (source.w * dst.w) * blended
        return SIMD4(rgb, source.w + dst.w * (1 - source.w))
    }

    /// Composites a premultiplied layer effect over a premultiplied backdrop. In the eight special modes,
    /// the effect's opacity and coverage (`src.w`) scale the color inside the blend instead of fading the result.
    @inline(__always)
    package static func compositeEffect(src: SIMD4<Float>, dst: SIMD4<Float>, mode: BlendMode,
                                        dissolveNoise: Float = 0) -> SIMD4<Float> {
        guard mode.scalesEffectOpacity else {
            return composite(src: src, dst: dst, mode: mode, dissolveNoise: dissolveNoise)
        }
        guard src.w > 0 else { return dst }
        guard dst.w > 0 else { return src }
        let fill = clamp(src.w, 0, 1)
        let straight = SIMD3(src.x, src.y, src.z) / src.w
        let backdrop = SIMD3(dst.x, dst.y, dst.z) / dst.w
        let blended: SIMD3<Float>
        if fill >= 1 {
            blended = blendColor(backdrop, straight, mode)
        } else if mode == .hardMix {
            blended = simd_clamp((backdrop - (1 - straight) * fill) / max(1 - fill, 1e-6), .zero, SIMD3(repeating: 1))
        } else if let neutral = mode.effectFillNeutral {
            blended = blendColor(backdrop, scaleFill(straight, fill, neutral: neutral), mode)
        } else {
            blended = blendColor(backdrop, straight, mode)
        }
        let bare = fill * (1 - dst.w)
        return SIMD4(straight * bare + dst.w * blended, bare + dst.w)
    }

    /// Cuts through `dst` to `backdrop`, draws the source there with its Fill and mixes the result back by the source's coverage.
    static func knockOut(src: SIMD4<Float>, dst: SIMD4<Float>, to backdrop: SIMD4<Float>, mode: BlendMode,
                         opacity: Float, fill: Float, dissolveNoise: Float) -> SIMD4<Float> {
        var coverage = clamp(src.w * opacity, 0, 1)
        if mode == .dissolve { coverage = coverage >= 1 || dissolveNoise < coverage ? 1 : 0 }
        guard coverage > 0 else { return dst }
        let cut = opaque(SIMD3(src.x, src.y, src.z) / src.w, over: backdrop, in: nil, mode: mode, fill: fill, coverage: coverage)
        return dst * (1 - coverage) + cut * coverage
    }

    /// What a Pass Through group with Fill below 100% lets its content blend with.
    struct GroupBackdrop: Sendable {
        /// The premultiplied composite below the group.
        let color: SIMD4<Float>
        let fill: Float
    }

    /// Composites onto the group's own premultiplied pixels, which start out empty and never include the backdrop.
    /// A blend mode still sees part of the backdrop through them: all of it at 100% Fill, less for lower Fill.
    static func composite(src: SIMD4<Float>, dst: SIMD4<Float>, over backdrop: GroupBackdrop, mode: BlendMode,
                          opacity: Float, fill: Float, dissolveNoise: Float) -> SIMD4<Float> {
        guard mode != .normal, mode != .passThrough, mode != .dissolve else {
            return composite(src: src, dst: dst, mode: mode, opacity: opacity, fill: fill, dissolveNoise: dissolveNoise)
        }
        let neutral = fill < 1 ? mode.fillNeutral : nil
        let source = src * clamp(neutral == nil ? opacity * fill : opacity, 0, 1)
        guard source.w > 0 else { return dst }
        let color = covered(dst, by: SIMD3(source.x, source.y, source.z) / source.w, coverage: source.w, over: backdrop, mode: mode,
                            fill: fill, neutral: neutral)
        return dst * (1 - source.w) + color * source.w
    }

    /// What a source turns the group's own pixels into where it covers them.
    private static func covered(_ dst: SIMD4<Float>, by straight: SIMD3<Float>, coverage: Float, over backdrop: GroupBackdrop,
                                mode: BlendMode, fill: Float, neutral: Float?) -> SIMD4<Float> {
        let shown = backdrop.color.w * (backdrop.fill + coverage) / (1 + coverage) * (1 - dst.w)
        let below = dst.w + shown
        var blended = straight
        if below > 0 {
            let through = backdrop.color.w > 0 ? backdrop.color * (shown / backdrop.color.w) : .zero
            let color = SIMD3(dst.x + through.x, dst.y + through.y, dst.z + through.z) / below
            blended = blendColor(color, neutral.map { scaleFill(straight, max(fill, 0), neutral: $0) } ?? straight, mode)
        }
        let bare = (neutral == nil ? 1 : max(fill, 0)) * (1 - below)
        return SIMD4(straight * bare + blended * below, bare + below)
    }

    /// An opaque color drawn with its Fill, for effects that blend with the result. In a Pass Through group with Fill below 100%,
    /// `coverage` decides how much of the backdrop the color blends with.
    static func opaque(_ color: SIMD3<Float>, over dst: SIMD4<Float>, in group: GroupBackdrop?, mode: BlendMode, fill: Float,
                       coverage: Float) -> SIMD4<Float> {
        guard let group, mode != .normal, mode != .passThrough, mode != .dissolve else {
            return composite(src: SIMD4(color, 1), dst: dst, mode: mode == .dissolve ? .normal : mode, fill: fill)
        }
        let neutral = mode.fillNeutral, amount = neutral == nil ? fill : 1
        let covered = covered(dst, by: color, coverage: coverage * amount, over: group, mode: mode, fill: fill, neutral: fill < 1 ? neutral : nil)
        return dst * (1 - amount) + covered * amount
    }

    @inline(__always)
    static func scaleFill(_ source: SIMD3<Float>, _ fill: Float, neutral: Float) -> SIMD3<Float> {
        neutral + (source - neutral) * fill
    }

    package static func dissolveSeed(_ id: LayerID) -> UInt32 { id.patternSeed }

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
        case .divide: return s <= 0 ? 1 : min(max(b / s, -Float.greatestFiniteMagnitude), 1)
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
    private static func sat(_ c: SIMD3<Float>) -> Float { min(simd_reduce_max(c) - simd_reduce_min(c), 1) }

    @inline(__always)
    private static func setSat(_ c: SIMD3<Float>, _ value: Float) -> SIMD3<Float> {
        let lo = simd_reduce_min(c), hi = simd_reduce_max(c)
        guard hi != lo else { return .zero }
        // Scale extreme channels before subtraction to keep the span finite.
        if max(abs(lo), abs(hi)) > 0x1p64 {
            let scale: Float = 0x1p-64
            return (c * scale - lo * scale) * value / (hi * scale - lo * scale)
        }
        return (c - lo) * value / (hi - lo)
    }

    @inline(__always)
    private static func setLum(_ c: SIMD3<Float>, _ l: Float) -> SIMD3<Float> {
        // The unit RGB cube contains only black and white at its luminance extremes.
        if l < 0 { return .zero }
        if l > 1 { return SIMD3(repeating: 1) }
        // Recenter very large colors before shifting by a unit luminance. Any
        // saturation above one has to be reduced by gamut clipping anyway.
        let color = simd_reduce_max(simd_abs(c)) > 16 ? setSat(c, sat(c)) : c
        var result = color + (l - lum(color))
        let lo = simd_reduce_min(result)
        if lo < 0 { result = l + (result - l) * l / (l - lo) }
        let hi = simd_reduce_max(result)
        if hi > 1 { result = l + (result - l) * (1 - l) / (hi - l) }
        return result
    }

    @inline(__always)
    private static func fitExtended(_ result: SIMD3<Float>, _ b: SIMD3<Float>, _ s: SIMD3<Float>) -> SIMD3<Float> {
        // Preserve rounding at the gamut edges for bounded inputs.
        let white = SIMD3<Float>(repeating: 1)
        let bounded = simd_clamp(result, .zero, white)
        if result == bounded { return result }
        if simd_reduce_min(simd_min(b, s)) < 0 || simd_reduce_max(simd_max(b, s)) > 1 { return bounded }
        return result
    }
}
