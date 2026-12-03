import ChromaCore
import CoreGraphics
import simd

enum DabInk: Sendable {
    case paint(SIMD4<Float>)
    case clone(PaintImage, IntPoint, IntRect)
    case erase
    case tone(@Sendable (SIMD4<Float>) -> SIMD4<Float>)
    case pattern(@Sendable (Int, Int) -> SIMD4<Float>)
    case replace(@Sendable (Int, Int, SIMD4<Float>) -> SIMD4<Float>)

    @inline(__always)
    func apply(to original: SIMD4<Float>, at x: Int, _ y: Int, coverage: Float,
               mode: BlendMode, preserveTransparency: Bool, extended: Bool = false) -> SIMD4<Float> {
        switch self {
        case .erase:
            return original * (1 - coverage)
        case .replace(let replacement):
            return Self.mix(replacement(x, y, original), over: original, coverage: coverage,
                            preserveTransparency: preserveTransparency, extended: extended)
        case .tone(let transfer):
            return Self.mix(transfer(original), over: original, coverage: coverage,
                            preserveTransparency: preserveTransparency, extended: extended)
        case .paint(let color):
            return paintComposite(color, over: original, mode: mode, opacity: coverage,
                                  preserveTransparency: preserveTransparency,
                                  noise: mode == .dissolve ? paintNoise(x, y) : 0)
        case .pattern(let sample):
            return paintComposite(sample(x, y), over: original, mode: mode, opacity: coverage,
                                  preserveTransparency: preserveTransparency,
                                  noise: mode == .dissolve ? paintNoise(x, y) : 0)
        case .clone(let image, let delta, let bounds):
            let source = IntPoint(x: x + delta.x, y: y + delta.y)
            guard bounds.contains(source) else { return original }
            return paintComposite(image.pixel(source.x, source.y), over: original, mode: mode, opacity: coverage,
                                  preserveTransparency: preserveTransparency,
                                  noise: mode == .dissolve ? paintNoise(x, y) : 0)
        }
    }

    /// Weighted associated color also handles opposite signed samples without overflowing their difference.
    @inline(__always)
    static func interpolate(_ original: SIMD4<Float>, _ effect: SIMD4<Float>, weight: Float) -> SIMD4<Float> {
        if weight == 1 { return effect }
        if effect == original { return original }
        return original * (1 - weight) + effect * weight
    }

    @inline(__always)
    static func mix(_ effect: SIMD4<Float>, over original: SIMD4<Float>, coverage: Float,
                    preserveTransparency: Bool, extended: Bool = false) -> SIMD4<Float> {
        let result = extended ? interpolate(original, effect, weight: coverage)
                              : original + (effect - original) * coverage
        if preserveTransparency {
            guard original.w > 0, result.w > 0 else { return original }
            if extended {
                let color = result * (original.w / result.w)
                return SIMD4(color.x, color.y, color.z, original.w)
            }
            return result * (original.w / result.w)
        }
        return result
    }
}

enum RetouchInk {
    static func preciseBlurOrSharpen(_ source: PaintImage, composite: Exact16CompositeSamples?, area: IntRect,
                                     canvas: IntRect, strength: Float, sharpen: Bool, extended: Bool = false) -> DabInk {
        let padded = area.insetBy(dx: -1, dy: -1).intersection(canvas)
        let sample: @Sendable (Int, Int) -> SIMD4<Float>
        if padded.area <= 8 * Tile.size * Tile.size {
            let pixels: ContentAwarePixels
            if let composite {
                pixels = composite.region(padded)
            } else {
                pixels = ContentAwarePixels(rect: padded, image: source)
            }
            sample = { pixels[$0, $1] }
        } else {
            sample = { x, y in composite?.pixel(x, y) ?? source.pixel(x, y) }
        }
        return .replace { x, y, original in
            let left = max(x - 1, padded.minX), right = min(x + 1, padded.maxX - 1)
            let above = max(y - 1, padded.minY), below = min(y + 1, padded.maxY - 1)
            let center = sample(x, y)
            let corners = sample(left, above) + sample(right, above) + sample(left, below) + sample(right, below)
            let sides = sample(x, above) + sample(x, below) + sample(left, y) + sample(right, y)
            let low = (corners + sides * 2 + center * 4) / 16
            if sharpen {
                return sharpened(center: center, low: low, strength: strength, alpha: original.w, extended: extended)
            }
            return extended ? DabInk.interpolate(original, low, weight: strength)
                            : original + (low - original) * strength
        }
    }

    static func blurOrSharpen(_ image: PaintImage, rect: IntRect, canvas: IntRect,
                              strength: Float, sharpen: Bool) -> DabInk {
        let padded = rect.insetBy(dx: -1, dy: -1).intersection(canvas)
        let pixels = image.read(padded)
        return .replace { x, y, original in
            let left = max(x - 1, padded.minX) - padded.x
            let right = min(x + 1, padded.maxX - 1) - padded.x
            let above = max(y - 1, padded.minY) - padded.y
            let below = min(y + 1, padded.maxY - 1) - padded.y
            let cx = x - padded.x, cy = y - padded.y
            let center = pixels.pixel(cx, cy)
            let corners = pixels.pixel(left, above) + pixels.pixel(right, above)
                + pixels.pixel(left, below) + pixels.pixel(right, below)
            let sides = pixels.pixel(cx, above) + pixels.pixel(cx, below)
                + pixels.pixel(left, cy) + pixels.pixel(right, cy)
            let low = (corners + sides * 2 + center * 4) / 16
            if sharpen {
                return sharpened(center: center, low: low, strength: strength, alpha: original.w)
            }
            return original + (low - original) * strength
        }
    }

    @inline(__always)
    private static func sharpened(center: SIMD4<Float>, low: SIMD4<Float>, strength: Float,
                                  alpha: Float, extended: Bool = false) -> SIMD4<Float> {
        let hi = RGBA(premultiplied: center)
        let lo = RGBA(premultiplied: low)
        let rgb = hi.simd + (hi.simd - lo.simd) * (strength * 2)
        if extended { return SIMD4(rgb.x * alpha, rgb.y * alpha, rgb.z * alpha, alpha) }
        return RGBA(r: clamp(rgb.x, 0, 1), g: clamp(rgb.y, 0, 1), b: clamp(rgb.z, 0, 1),
                    a: alpha).premultiplied
    }

    static func tone(_ id: ToolID, range: ToneRange, exposure: Float, sponge: SpongeMode,
                     cacheTransfer: Bool, extended: Bool = false) -> DabInk {
        if extended {
            switch id {
            case .dodge: return .replace { _, _, pixel in extendedExposure(pixel, range, stops: exposure) }
            case .burn: return .replace { _, _, pixel in extendedExposure(pixel, range, stops: -exposure) }
            default: return .replace { _, _, pixel in extendedSponge(pixel, mode: sponge, amount: exposure) }
            }
        }
        let transfer: @Sendable (SIMD4<Float>) -> SIMD4<Float> = { original in
            guard original.w > 0 else { return original }
            let color = RGBA(premultiplied: original)
            let luma = clamp(color.luma, 0, 1)
            let rgb = SIMD3(color.r, color.g, color.b)
            if id == .sponge {
                let scale = sponge == .saturate ? 1 + exposure : 1 - exposure
                let adjusted = SIMD3(repeating: luma) + (rgb - SIMD3(repeating: luma)) * scale
                return normalized(adjusted, alpha: original.w)
            }
            let amount = exposure * influence(range, luma: luma)
            // Symmetric exposure curves protect pure black/white and give the
            // selected tonal range the greatest change.
            func channel(_ c: Float) -> Float {
                let v = clamp(c, 0, 1)
                return id == .dodge ? pow(v, 1 / (1 + 2 * amount)) : pow(v, 1 + 2 * amount)
            }
            return RGBA(r: channel(color.r), g: channel(color.g), b: channel(color.b),
                        a: original.w).premultiplied
        }
        return cacheTransfer ? .tone(transfer) : .replace { _, _, original in transfer(original) }
    }

    private static func influence(_ range: ToneRange, luma: Float) -> Float {
        switch range {
        case .shadows: (1 - luma) * (1 - luma)
        case .midtones: 4 * luma * (1 - luma)
        case .highlights: luma * luma
        }
    }

    /// Dodge adds and Burn removes exposure on signed channels, with tone selection clamped at black and white.
    private static func extendedExposure(_ pixel: SIMD4<Float>, _ range: ToneRange, stops: Float) -> SIMD4<Float> {
        guard pixel.w > 0 else { return pixel }
        let associatedLuma = simd_dot(SIMD3(pixel.x, pixel.y, pixel.z), SIMD3(0.299, 0.587, 0.114))
        let weight = influence(range, luma: clamp(associatedLuma / pixel.w, 0, 1))
        let gain = exp2(stops * weight)
        // A finite input that exceeds the representable Float32 range saturates at its signed endpoint.
        let limit = Float.greatestFiniteMagnitude
        return SIMD4(clamp(pixel.x * gain, -limit, limit), clamp(pixel.y * gain, -limit, limit),
                     clamp(pixel.z * gain, -limit, limit), pixel.w)
    }

    /// Sponge scales signed chroma about the original luminance across the extended RGB range.
    private static func extendedSponge(_ pixel: SIMD4<Float>, mode: SpongeMode, amount: Float) -> SIMD4<Float> {
        guard pixel.w > 0 else { return pixel }
        let rgb = SIMD3<Double>(Double(pixel.x), Double(pixel.y), Double(pixel.z))
        let luma = simd_dot(rgb, SIMD3(0.299, 0.587, 0.114))
        let limit = Double(Float.greatestFiniteMagnitude)
        let delta = (rgb - luma) * Double(mode == .saturate ? amount : -amount)
        // Limit the common chroma scale at the representable bounds to keep luminance.
        var scale = 1.0
        for channel in 0..<3 {
            if delta[channel] > 0 { scale = min(scale, (limit - rgb[channel]) / delta[channel]) }
            if delta[channel] < 0 { scale = min(scale, (-limit - rgb[channel]) / delta[channel]) }
        }
        return SIMD4(SIMD3<Float>(rgb + delta * scale), pixel.w)
    }

    static func normalized(_ rgb: SIMD3<Float>, alpha: Float) -> SIMD4<Float> {
        RGBA(r: clamp(rgb.x, 0, 1), g: clamp(rgb.y, 0, 1), b: clamp(rgb.z, 0, 1),
             a: alpha).premultiplied
    }
}

/// A dab carries the live color from its previous footprint. A fixed composite
/// snapshot supplies the underlying layers without sampling the same stroke twice.
struct SmudgeInk: Sendable {
    let strength: Float
    let fingerColor: SIMD4<Float>?
    let merged: PaintImage?
    let initial: PaintImage
    var previousCenter: IntPoint?
    // Keep the mixer reservoir out of the inline ink payload shared by all strokes.
    indirect enum Mixer: Sendable { case reservoir(MixerBrushInk) }
    var mixer: Mixer?
    var preciseMerged: Exact16CompositeSamples?

    mutating func preciseDab(at center: IntPoint, rect: IntRect, canvas: IntRect,
                             live: Exact16LiveStroke, shouldContinue: () -> Bool) throws -> DabInk? {
        let previous = previousCenter
        let strength = self.strength
        previousCenter = center
        if previous == nil, let fingerColor {
            return .replace { _, _, original in original + (fingerColor - original) * strength }
        }
        guard let previous, previous != center else { return nil }
        let shift = previous - center
        let readRect = rect.offset(by: shift).intersection(canvas)
        guard !readRect.isEmpty else { return nil }
        let pickup = try live.capture(readRect, shouldContinue: shouldContinue)
        let merged = preciseMerged, initial = self.initial
        return .replace { x, y, original in
            let u = x + shift.x, v = y + shift.y
            guard readRect.contains(IntPoint(x: u, y: v)) else { return original }
            var color = pickup.pixel(u, v)
            if let merged {
                color = Self.mergedPickup(live: color, initial: initial.pixel(u, v), composite: merged.pixel(u, v))
            }
            return original + (color - original) * strength
        }
    }

    mutating func dab(at center: IntPoint, rect: IntRect, canvas: IntRect,
                      live: PaintImage, extended: Bool = false) -> DabInk? {
        let previous = previousCenter
        let strength = self.strength
        previousCenter = center
        if previous == nil, let fingerColor {
            return .replace { _, _, original in original + (fingerColor - original) * strength }
        }
        guard let previous, previous != center else { return nil }
        let shift = previous - center
        let readRect = rect.offset(by: shift).intersection(canvas)
        guard !readRect.isEmpty else { return nil }
        if extended, case .raster(let raster) = live {
            let pickup = ContentAwarePixels(rect: readRect, values: raster.readFloatPixels(in: readRect))
            let base = preciseMerged?.region(readRect), initial = self.initial
            return .replace { x, y, original in
                let u = x + shift.x, v = y + shift.y
                guard readRect.contains(IntPoint(x: u, y: v)) else { return original }
                var color = pickup[u, v]
                if let base {
                    color = Self.mergedPickup(live: color, initial: initial.pixel(u, v), composite: base[u, v],
                                              preserveExtendedColor: true)
                }
                return DabInk.interpolate(original, color, weight: strength)
            }
        }
        let pickup = live.read(readRect)
        let base = merged?.read(readRect)
        let old = base.map { _ in initial.read(readRect) }
        return .replace { x, y, original in
            let u = x + shift.x - readRect.x, v = y + shift.y - readRect.y
            guard pickup.bounds.contains(IntPoint(x: u, y: v)) else { return original }
            var color = pickup.pixel(u, v)
            if let base, let old {
                let composite = base.pixel(u, v)
                let initial = old.pixel(u, v)
                color = Self.mergedPickup(live: color, initial: initial, composite: composite)
            }
            return original + (color - original) * strength
        }
    }

    static func mergedPickup(live: SIMD4<Float>, initial: SIMD4<Float>, composite: SIMD4<Float>,
                             preserveExtendedColor: Bool = false) -> SIMD4<Float> {
        // Carry the merged sample verbatim until the target receives pigment from this stroke.
        var color = live
        if live == initial { color = composite }
        else if initial.w < 1 { color += (composite - initial) * ((1 - live.w) / (1 - initial.w)) }
        else { color += composite - initial }
        let alpha = clamp(color.w, 0, 1)
        if preserveExtendedColor { return SIMD4(color.x, color.y, color.z, alpha) }
        return SIMD4(clamp(color.x, 0, alpha), clamp(color.y, 0, alpha), clamp(color.z, 0, alpha), alpha)
    }
}
