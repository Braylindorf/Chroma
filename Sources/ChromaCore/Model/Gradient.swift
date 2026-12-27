import PrismColorCore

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

    package static func color(at t: Float, sortedStops st: [Stop]) -> RGBA {
        Gradient(stops: st).sample(at: t, sortedStops: st)
    }

    package func sample(at t: Float, sortedStops st: [Stop], components: [SIMD3<Double>]? = nil) -> RGBA {
        guard let first = st.first else { return .clear }
        if t <= first.location || st.count == 1 { return first.color }
        for i in 0..<(st.count - 1) {
            let a = st[i], b = st[i + 1]
            if t <= b.location {
                let span = max(b.location - a.location, 1e-6)
                var u = (t - a.location) / span
                let m = clamp(a.midpoint, 0.01, 0.99)
                // Remap so u == m lands at 0.5.
                u = u < m ? 0.5 * u / m : 0.5 + 0.5 * (u - m) / (1 - m)
                let method = interpolation ?? .classic
                if method == .smooth {
                    // Symmetric fit to a two-color ramp. Smooth ignores the smoothness slider.
                    let v = u * (1 - u)
                    u -= 0.4 * v * (1 - 2 * u) * (1 - 3 * v)
                } else if let smoothness {
                    // At full strength the position is halfway between linear and smoothstep.
                    u += Float(smoothness) * u * (1 - u) * (u - 0.5)
                }
                if method == .classic { return RGBA(a.color.simd + (b.color.simd - a.color.simd) * u) }
                if u == 0 { return a.color }
                if u == 1 { return b.color }
                let left = components?[i] ?? self.components(a.color)
                let right = components?[i + 1] ?? self.components(b.color)
                let mixed = left + (right - left) * Double(u)
                return encodedColor(mixed, alpha: a.color.a + (b.color.a - a.color.a) * u)
            }
        }
        return st.last?.color ?? first.color
    }

    private func components(_ color: RGBA) -> SIMD3<Double> {
        let transfer = TransferFunction.sRGB
        let linear = SIMD3(transfer.decode(Double(color.r)), transfer.decode(Double(color.g)),
                           transfer.decode(Double(color.b)))
        return interpolation == .linear ? linear : GradingSpaceConversion(.oklab(.rec709)).evaluate(linear)
    }

    private func encodedColor(_ mixed: SIMD3<Double>, alpha: Float) -> RGBA {
        let rgb = interpolation == .linear ? mixed : GradingSpaceConversion(.oklab(.rec709), inverse: true).evaluate(mixed)
        func encoded(_ value: Double) -> Float { Float(clamp(TransferFunction.sRGB.encode(value), 0, 1)) }
        return RGBA(r: encoded(rgb.x), g: encoded(rgb.y), b: encoded(rgb.z), a: alpha)
    }

    /// Lookup table of `count` straight-alpha colors (for shaders and fast fills).
    public func lut(count: Int = 256) -> [RGBA] {
        let sorted = stops.sorted { $0.location < $1.location }
        // Convert each stop once when the table samples the same segment repeatedly.
        let converted = (interpolation ?? .classic) != .classic && sorted.count < count
            ? sorted.map { components($0.color) } : nil
        return (0..<count).map {
            sample(at: Float($0) / Float(max(count - 1, 1)), sortedStops: sorted, components: converted)
        }
    }
}

public enum GradientStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case linear, radial, angle, reflected, diamond
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}
