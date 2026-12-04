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

    /// Straight-alpha color at t ∈ 0…1 (linear RGB interpolation in encoded space, with midpoints).
    public func color(at t: Float) -> RGBA {
        Self.color(at: t, sortedStops: stops.sorted { $0.location < $1.location })
    }

    package static func color(at t: Float, sortedStops st: [Stop]) -> RGBA {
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
                return RGBA(a.color.simd + (b.color.simd - a.color.simd) * u)
            }
        }
        return st.last?.color ?? first.color
    }

    /// Lookup table of `count` straight-alpha colors (for shaders and fast fills).
    public func lut(count: Int = 256) -> [RGBA] {
        let sorted = stops.sorted { $0.location < $1.location }
        return (0..<count).map { Self.color(at: Float($0) / Float(max(count - 1, 1)), sortedStops: sorted) }
    }
}

public enum GradientStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case linear, radial, angle, reflected, diamond
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}
