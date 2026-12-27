import PrismColorCore
import simd

/// A color gradient with straight-alpha stops. Locations 0…1, sorted on use.
public struct Gradient: Codable, Sendable, Equatable, Hashable {
    public struct Stop: Codable, Sendable, Equatable, Hashable {
        public var location: Float
        public var color: RGBA
        /// Midpoint between this stop and the next, 0…1 (0.5 = linear).
        public var midpoint: Float
        public init(location: Float, color: RGBA, midpoint: Float = 0.5) {
            self.location = location; self.color = color; self.midpoint = midpoint
        }
    }
    /// Imported ramps can specify a color space and a smoothness fraction.
    /// Unspecified settings keep the component interpolation of native presets.
    package enum Interpolation: String, Codable, Sendable {
        case classic, linear, perceptual, smooth
    }
    package var interpolation: Interpolation?
    package var smoothness: Double?

    public var name: String
    public var stops: [Stop]

    public init(name: String = "Custom", stops: [Stop]) { self.name = name; self.stops = stops }

    public static func twoColor(_ a: RGBA, _ b: RGBA, name: String = "Custom") -> Gradient {
        Gradient(name: name, stops: [Stop(location: 0, color: a), Stop(location: 1, color: b)])
    }
    public static let blackWhite = twoColor(.black, .white, name: "Black, White")

    package func mappingColors(_ convert: (RGBA) throws -> RGBA) rethrows -> Gradient {
        var result = self
        for i in result.stops.indices { result.stops[i].color = try convert(result.stops[i].color) }
        return result
    }

    /// Straight-alpha color at t ∈ 0…1, honoring each segment’s midpoint.
    public func color(at t: Float) -> RGBA {
        sample(at: t, sortedStops: stops.sorted { $0.location < $1.location })
    }

    // The paint tool calls this for every pixel on exact layers. Keep the default
    // component path independent of the gradient name and any color transforms.
    package static func color(at t: Float, sortedStops stops: [Stop]) -> RGBA {
        sample(at: t, stops: stops, method: .classic, smoothness: 0, converted: nil)
    }

    package func sample(at t: Float, sortedStops stops: [Stop]) -> RGBA {
        Self.sample(at: t, stops: stops, method: interpolation ?? .classic, smoothness: smoothness ?? 0, converted: nil)
    }

    @inline(__always)
    private static func sample(at t: Float, stops: [Stop], method: Interpolation, smoothness: Double,
                               converted: [SIMD4<Double>]?) -> RGBA {
        guard let first = stops.first else { return .clear }
        if t <= first.location || stops.count == 1 { return first.color }
        for i in 0..<(stops.count - 1) {
            let a = stops[i], b = stops[i + 1]
            if t <= b.location {
                let span = max(b.location - a.location, 1e-6)
                var u = (t - a.location) / span
                let m = clamp(a.midpoint, 0.01, 0.99)
                u = u < m ? 0.5 * u / m : 0.5 + 0.5 * (u - m) / (1 - m)
                if method == .classic && smoothness == 0 {
                    return RGBA(a.color.simd + (b.color.simd - a.color.simd) * u)
                }
                if u == 0 { return a.color }
                if u == 1 { return b.color }
                return interpolate(stops, segment: i, position: Double(u), method: method,
                                   smoothness: smoothness, converted: converted)
            }
        }
        return stops.last?.color ?? first.color
    }

    private static func interpolate(_ stops: [Stop], segment i: Int, position t: Double, method: Interpolation,
                                    smoothness: Double, converted: [SIMD4<Double>]?) -> RGBA {
        func point(_ index: Int) -> SIMD4<Double> {
            converted?[index] ?? Self.components(stops[index].color, method: method)
        }
        let a = point(i), b = point(i + 1)
        var mixed = a + (b - a) * t
        if method == .smooth {
            // Symmetric fit to a two-color ramp. Smooth ignores the smoothness slider.
            let v = t * (1 - t)
            let correction: Double = 0.4 * v * (1 - 2 * t) * (1 - 3 * v)
            mixed -= (b - a) * correction
        } else if smoothness > 0 {
            // Uniform Catmull-Rom tangents use neighboring values, independent
            // of knot spacing. Repeating the end stops halves the end tangents.
            let start = (b - (i == 0 ? a : point(i - 1))) * 0.5
            let end = ((i + 2 == stops.count ? b : point(i + 2)) - a) * 0.5
            let t2 = t * t, t3 = t2 * t
            let values = a * (2 * t3 - 3 * t2 + 1) + b * (3 * t2 - 2 * t3)
            let hermite = values + start * (t3 - 2 * t2 + t) + end * (t3 - t2)
            mixed += (hermite - mixed) * smoothness
            mixed = simd_clamp(mixed, simd_min(a, b), simd_max(a, b))
        }
        if method == .classic { return RGBA(SIMD4<Float>(mixed)) }
        let components = SIMD3(mixed.x, mixed.y, mixed.z)
        let rgb = method == .linear ? components : GradingSpaceConversion(.oklab(.rec709), inverse: true).evaluate(components)
        func encoded(_ value: Double) -> Float { Float(clamp(TransferFunction.sRGB.encode(value), 0, 1)) }
        return RGBA(r: encoded(rgb.x), g: encoded(rgb.y), b: encoded(rgb.z), a: Float(mixed.w))
    }

    private static func components(_ color: RGBA, method: Interpolation) -> SIMD4<Double> {
        if method == .classic { return SIMD4<Double>(color.simd) }
        let transfer = TransferFunction.sRGB
        let linear = SIMD3(transfer.decode(Double(color.r)), transfer.decode(Double(color.g)),
                           transfer.decode(Double(color.b)))
        let rgb = method == .linear ? linear : GradingSpaceConversion(.oklab(.rec709)).evaluate(linear)
        return SIMD4(rgb, Double(color.a))
    }

    /// Lookup table of `count` straight-alpha colors (for shaders and fast fills).
    public func lut(count: Int = 256) -> [RGBA] {
        let sorted = stops.sorted { $0.location < $1.location }
        let method = interpolation ?? .classic
        let strength = smoothness ?? 0
        let converted = method != .classic && sorted.count < count
            ? sorted.map { Self.components($0.color, method: method) } : nil
        return (0..<count).map {
            Self.sample(at: Float($0) / Float(max(count - 1, 1)), stops: sorted, method: method,
                        smoothness: strength, converted: converted)
        }
    }
}

public enum GradientStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case linear, radial, angle, reflected, diamond
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}
