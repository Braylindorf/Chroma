import Foundation
import simd

public enum AdjustmentMath {
    /// Applies an adjustment to one straight-alpha color (rgb 0…1, alpha untouched).
    public static func apply(_ adjustment: Adjustment, to c: SIMD4<Float>) -> SIMD4<Float> {
        let rgb = prepare(adjustment)(c.rgb, .zero)
        return SIMD4(rgb, c.w)
    }

    /// Applies an adjustment to a premultiplied buffer with optional per-pixel coverage.
    public static func apply(_ adjustment: Adjustment, to buffer: inout PixelBuffer, mask: ((Int, Int) -> Float)? = nil) {
        let transform = prepare(adjustment)
        let width = buffer.width
        let height = buffer.height
        buffer.data.withUnsafeMutableBufferPointer { data in
            for y in 0..<height {
                var i = y * width * 4
                for x in 0..<width {
                    defer { i += 4 }
                    let alpha = Float(data[i + 3])
                    guard alpha > 0 else { continue }
                    let coverage = clamp(mask?(x, y) ?? 1, 0, 1)
                    guard coverage > 0 else { continue }
                    let pixel = SIMD3(Float(data[i]), Float(data[i + 1]), Float(data[i + 2]))
                    let adjusted = transform(pixel / alpha, SIMD2(UInt32(truncatingIfNeeded: x), UInt32(truncatingIfNeeded: y))) * alpha
                    let result = pixel + (adjusted - pixel) * coverage
                    data[i] = Float16(result.x)
                    data[i + 1] = Float16(result.y)
                    data[i + 2] = Float16(result.z)
                }
            }
        }
    }

    /// Samples the same shape-preserving cubic spline used by the Metal adjustment.
    public static func curveLUT(_ points: [CurvePoint], count: Int = 256) -> [Float] {
        let curve = AdjustmentCurve(points)
        return (0..<max(0, count)).map { curve.sample(Float($0) / Float(max(count - 1, 1))) }
    }

    /// Samples adjustments whose output channels each depend only on the corresponding input channel.
    public static func channelLUTs(_ adjustment: Adjustment, count: Int = 256) -> (r: [Float], g: [Float], b: [Float])? {
        switch adjustment {
        case .brightnessContrast, .levels, .curves, .exposure, .invert, .posterize:
            let transform = prepare(adjustment)
            let samples = (0..<max(0, count)).map {
                transform(SIMD3(repeating: Float($0) / Float(max(count - 1, 1))), .zero)
            }
            return (samples.map(\.x), samples.map(\.y), samples.map(\.z))
        default:
            return nil
        }
    }

    static func prepare(_ adjustment: Adjustment) -> @Sendable (SIMD3<Float>, SIMD2<UInt32>) -> SIMD3<Float> {
        switch adjustment {
        case .brightnessContrast(let p):
            let gain = exp2(-2.5 * p.brightness / 150)
            let contrast = p.contrast / 100
            return { c, _ in
                if p.useLegacy {
                    return unit((c - 0.5) * max(0, 1 + contrast) + (0.5 + p.brightness / 255))
                }
                // A midtone exposure curve and endpoint-preserving contrast roll-off.
                let x = c / (c + (1 - c) * gain)
                if contrast < 0 { return x + (0.5 - x) * -contrast }
                return unit(x + 2 * contrast * (2 * x - 1) * x * (1 - x))
            }
        case .levels(let p):
            return { c, _ in
                SIMD3(level(level(c.x, p.red), p.rgb),
                      level(level(c.y, p.green), p.rgb),
                      level(level(c.z, p.blue), p.rgb))
            }
        case .curves(let p):
            let master = AdjustmentCurve(p.rgb)
            let red = AdjustmentCurve(p.red), green = AdjustmentCurve(p.green), blue = AdjustmentCurve(p.blue)
            return { c, _ in SIMD3(master.sample(red.sample(c.x)), master.sample(green.sample(c.y)), master.sample(blue.sample(c.z))) }
        case .exposure(let p):
            let gain = exp2(p.exposure), tone = p.toneGamma, power = 1 / (max(0.01, p.gamma) * tone)
            return { c, _ in
                SIMD3(expose(c.x, gain, p.offset, tone, power), expose(c.y, gain, p.offset, tone, power),
                      expose(c.z, gain, p.offset, tone, power))
            }
        case .vibrance(let p):
            return { c, _ in
                var hsl = toHSL(c)
                let skin = max(0, 1 - abs(hsl.x - 0.08) / 0.12)
                let vibrance = p.vibrance / 100 * (1 - 0.75 * skin)
                let weight = vibrance >= 0 ? (1 - hsl.y) : hsl.y
                hsl.y = saturate(hsl.y + vibrance * weight * hsl.y, p.saturation / 100)
                return fromHSL(hsl)
            }
        case .hueSaturation(let p):
            let ranges = p.activeRanges
            if !ranges.isEmpty {
                let master = SIMD3(p.hue / 360, p.saturation / 100, p.lightness / 100)
                return { c, _ in
                    var hsl = toHSL(c)
                    var shift = master
                    if hsl.y > 0 {
                        let hue = hsl.x * 360
                        for (bounds, rangeShift) in ranges {
                            shift += rangeShift * hueRangeWeight(hue, bounds: bounds)
                        }
                    }
                    if shift == .zero { return c }
                    hsl.x += shift.x
                    hsl.y = saturate(hsl.y, shift.y)
                    let lightness = clamp(shift.z, -1, 1)
                    hsl.z += (lightness < 0 ? hsl.z : 1 - hsl.z) * lightness
                    return fromHSL(hsl)
                }
            }
            return { c, _ in
                var hsl = toHSL(c)
                if p.colorize {
                    hsl.x = p.hue / 360
                    hsl.y = clamp(p.saturation / 100, 0, 1)
                    hsl.z = luma(c)
                } else {
                    hsl.x += p.hue / 360
                    hsl.y = saturate(hsl.y, p.saturation / 100)
                }
                let lightness = p.lightness / 100
                hsl.z += (lightness < 0 ? hsl.z : 1 - hsl.z) * lightness
                return fromHSL(hsl)
            }
        case .colorBalance(let p):
            return { c, _ in
                let tone = luma(c)
                let shadows = 1 - smooth(0, 0.5, tone)
                let highlights = smooth(0.5, 1, tone)
                var out = c + (p.shadows * shadows + p.midtones * (1 - shadows - highlights) + p.highlights * highlights) / 100
                if p.preserveLuminosity { out = setLuma(out, tone) }
                return unit(out)
            }
        case .blackAndWhite(let p):
            let weights = [p.reds, p.yellows, p.greens, p.cyans, p.blues, p.magentas]
            return { c, _ in
                let hsl = toHSL(c)
                let sector = hsl.x * 6
                let i = min(Int(sector), 5)
                let weight = lerp(weights[i], weights[(i + 1) % 6], sector - Float(i)) / 100
                let minimum = c.min()
                let gray = clamp(minimum + (c.max() - minimum) * weight, 0, 1)
                guard let tint = p.tint else { return SIMD3(repeating: gray) }
                return SIMD3(repeating: gray) + (setLuma(tint.simd.rgb, gray) - gray) * tint.a
            }
        case .photoFilter(let p):
            return { c, _ in
                let tint = p.color.simd.rgb
                // Tint the transmitted light toward the filter color, scaling with density.
                let out = c * (1 - (1 - tint) * (p.density / 100))
                return p.preserveLuminosity ? setLuma(out, luma(c)) : unit(out)
            }
        case .channelMixer(let p):
            return { c, _ in
                let input = SIMD4(c, 1)
                let red = dot(input, p.red) / 100
                if p.monochrome { return SIMD3(repeating: clamp(red, 0, 1)) }
                return unit(SIMD3(red, dot(input, p.green) / 100, dot(input, p.blue) / 100))
            }
        case .selectiveColor(let p):
            let adjustments = SelectiveColorRange.allCases.map { (p.ranges[$0] ?? .zero) / 100 }
            return { c, _ in
                let low = c.min(), high = c.max()
                let mid = max(min(c.x, c.y), min(max(c.x, c.y), c.z))
                let weights: [Float] = [
                    c.x == high ? high - mid : 0, c.z == low ? mid - low : 0,
                    c.y == high ? high - mid : 0, c.x == low ? mid - low : 0,
                    c.z == high ? high - mid : 0, c.y == low ? mid - low : 0,
                    max(2 * low - 1, 0), max(1 - abs(high - 0.5) - abs(low - 0.5), 0),
                    max(1 - 2 * high, 0),
                ]
                var change = SIMD3<Float>.zero
                for i in weights.indices where weights[i] > 0 {
                    let a = adjustments[i]
                    var delta = (1 - a.rgb) * (1 - a.w) - 1
                    if !p.absolute { delta *= 1 - c }
                    let limit = weights[i]
                    change += simd_clamp(delta * limit, -c * limit, (1 - c) * limit)
                }
                return unit(c + change)
            }
        case .invert:
            return { c, _ in 1 - c }
        case .posterize(let levels):
            let n = Float(clamp(levels, 2, 255))
            return { c, _ in
                SIMD3(min(floor(c.x * n), n - 1), min(floor(c.y * n), n - 1), min(floor(c.z * n), n - 1)) / (n - 1)
            }
        case .threshold(let level):
            return { c, _ in SIMD3(repeating: luma(c) >= level ? 1 : 0) }
        case .gradientMap(let p):
            let gradient = AdjustmentGradient(p.gradient)
            return { c, xy in
                var t = luma(c)
                if p.reverse { t = 1 - t }
                if p.dither {
                    let bits = adjustmentHash(xy.x &* 0x9e3779b9 ^ xy.y &* 0x85ebca6b)
                    t += (Float(bits >> 8) / 16_777_216 - 0.5) / 255
                }
                return gradient.sample(clamp(t, 0, 1))
            }
        case .desaturate:
            return { c, _ in SIMD3(repeating: (c.min() + c.max()) * 0.5) }
        }
    }

    private static func level(_ x: Float, _ p: LevelsChannel) -> Float {
        let normalized = clamp((x - p.inputBlack) / max(p.inputWhite - p.inputBlack, 1e-6), 0, 1)
        return clamp(lerp(p.outputBlack, p.outputWhite, pow(normalized, 1 / max(0.01, p.gamma))), 0, 1)
    }

    /// Gain and offset on light, with one power for the gamma correction and the return to encoded values.
    private static func expose(_ x: Float, _ gain: Float, _ offset: Float, _ tone: Float, _ power: Float) -> Float {
        pow(clamp(pow(max(x, 0), tone) * gain + offset, 0, 1), power)
    }

    private static func saturate(_ value: Float, _ amount: Float) -> Float {
        clamp(value + value * amount, 0, 1)
    }

    private static func hueRangeWeight(_ hue: Float, bounds: SIMD4<Float>) -> Float {
        let delta = hue - bounds.x
        let distance = delta < 0 ? delta + 360 : delta
        if distance < bounds.y { return distance / bounds.y }
        if distance <= bounds.z { return 1 }
        if distance < bounds.w { return (bounds.w - distance) / (bounds.w - bounds.z) }
        return 0
    }

    private static func toHSL(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let high = c.max(), low = c.min()
        let chroma = high - low, light = (high + low) * 0.5
        guard chroma > 1e-7 else { return SIMD3(0, 0, light) }
        let hue: Float
        if high == c.x { hue = (c.y - c.z) / chroma }
        else if high == c.y { hue = 2 + (c.z - c.x) / chroma }
        else { hue = 4 + (c.x - c.y) / chroma }
        let turns = hue / 6
        return SIMD3(turns - floor(turns), chroma / max(1 - abs(2 * light - 1), 1e-7), light)
    }

    private static func fromHSL(_ hsl: SIMD3<Float>) -> SIMD3<Float> {
        let h = (hsl.x - floor(hsl.x)) * 6
        let raw = SIMD3(abs(h - 3) - 1, 2 - abs(h - 2), 2 - abs(h - 4))
        return unit(hsl.z + (unit(raw) - 0.5) * ((1 - abs(2 * hsl.z - 1)) * hsl.y))
    }

    private static func setLuma(_ c: SIMD3<Float>, _ target: Float) -> SIMD3<Float> {
        // Only black and white have the luminance extremes of the unit RGB cube.
        if target <= 0 { return .zero }
        if target >= 1 { return SIMD3(repeating: 1) }
        let shifted = c + (target - luma(c))
        let low = shifted.min(), high = shifted.max()
        var scale: Float = 1
        if low < 0 { scale = min(scale, target / (target - low)) }
        if high > 1 { scale = min(scale, (1 - target) / (high - target)) }
        return unit(target + (shifted - target) * scale)
    }

    private static func smooth(_ start: Float, _ end: Float, _ v: Float) -> Float {
        let t = clamp((v - start) / (end - start), 0, 1)
        return t * t * (3 - 2 * t)
    }

    private static func luma(_ c: SIMD3<Float>) -> Float { dot(c, SIMD3(0.299, 0.587, 0.114)) }

    private static func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

    private static func unit(_ c: SIMD3<Float>) -> SIMD3<Float> { simd_clamp(c, .zero, SIMD3(repeating: 1)) }
}

// These tables are also packed into the immutable Metal parameter buffer.
package struct AdjustmentCurve {
    package let segments: [SIMD4<Float>]
    package let first: Float
    package let last: Float

    package init(_ points: [CurvePoint]) {
        var knots: [CurvePoint] = []
        for p in points.filter({ $0.x.isFinite && $0.y.isFinite }).sorted(by: { $0.x < $1.x }) {
            let knot = CurvePoint(clamp(p.x, 0, 1), clamp(p.y, 0, 1))
            if knots.last?.x == knot.x { knots[knots.count - 1] = knot }
            else { knots.append(knot) }
        }
        if knots.isEmpty { knots = CurvePoint.identity }
        first = knots[0].y
        last = knots[knots.count - 1].y
        guard knots.count > 1 else { segments = []; return }

        let widths = zip(knots, knots.dropFirst()).map { $1.x - $0.x }
        let slopes = zip(knots, knots.dropFirst()).map { ($1.y - $0.y) / max($1.x - $0.x, Float.leastNormalMagnitude) }
        // Shape-preserving cubic Hermite: use a weighted harmonic mean between knots,
        // and flatten the tangent when the curve changes direction.
        var tangents = Array(repeating: Float(0), count: knots.count)
        tangents[0] = slopes[0]
        tangents[knots.count - 1] = slopes[slopes.count - 1]
        for i in 1..<(knots.count - 1) {
            let a = slopes[i - 1], b = slopes[i]
            guard (a > 0 && b > 0) || (a < 0 && b < 0) else { continue }
            let weight = (2 * widths[i] + widths[i - 1]) / (3 * (widths[i] + widths[i - 1]))
            tangents[i] = 1 / (weight / a + (1 - weight) / b)
        }
        var rows: [SIMD4<Float>] = []
        for i in widths.indices {
            let a = knots[i], b = knots[i + 1]
            rows.append(SIMD4(a.x, b.x, a.y, b.y))
            let width = widths[i]
            // Evaluate in normalized segment coordinates so narrow segments stay well conditioned.
            let dy = b.y - a.y
            let m0 = i == 0 ? dy : width * tangents[i]
            let m1 = i == widths.count - 1 ? dy : width * tangents[i + 1]
            rows.append(SIMD4(m0, m1, 0, 0))
        }
        segments = rows
    }

    func sample(_ x: Float) -> Float {
        guard !segments.isEmpty, x > segments[0].x else { return first }
        guard x < segments[segments.count - 2].y else { return last }
        var low = 0, high = segments.count / 2 - 1
        while low < high {
            let mid = (low + high) / 2
            if x <= segments[mid * 2].y { high = mid } else { low = mid + 1 }
        }
        let p = segments[low * 2], m = segments[low * 2 + 1]
        if x == p.y { return p.w }
        let t = (x - p.x) / (p.y - p.x)
        let d = p.w - p.z
        return clamp(p.z + t * (m.x + t * (3 * d - 2 * m.x - m.y + t * (m.x + m.y - 2 * d))), 0, 1)
    }
}

package struct AdjustmentGradient {
    package let stops: [Gradient.Stop]

    package init(_ gradient: Gradient) {
        stops = gradient.stops.filter { $0.location.isFinite }.sorted { $0.location < $1.location }
    }

    func sample(_ x: Float) -> SIMD3<Float> {
        guard let first = stops.first else { return .zero }
        guard x > first.location else { return first.color.simd.rgb }
        for (a, b) in zip(stops, stops.dropFirst()) where x <= b.location {
            let t = (x - a.location) / max(b.location - a.location, 1e-6)
            let m = clamp(a.midpoint, 0.01, 0.99)
            let u = t < m ? 0.5 * t / m : 0.5 + 0.5 * (t - m) / (1 - m)
            return mix(a.color.simd.rgb, b.color.simd.rgb, t: u)
        }
        return (stops.last ?? first).color.simd.rgb
    }
}

private func adjustmentHash(_ x: UInt32) -> UInt32 {
    var bits = x
    bits = (bits ^ (bits >> 16)) &* 0x7feb352d
    bits = (bits ^ (bits >> 15)) &* 0x846ca68b
    return bits ^ (bits >> 16)
}

private extension SIMD4<Float> {
    var rgb: SIMD3<Float> { SIMD3(x, y, z) }
}
