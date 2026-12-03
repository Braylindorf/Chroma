import Darwin

/// The six adjustable hue bands, in PSD record order.
public enum HueSaturationRange: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case reds, yellows, greens, cyans, blues, magentas

    fileprivate var fadeInStart: Float {
        switch self {
        case .reds: 315
        case .yellows: 15
        case .greens: 75
        case .cyans: 135
        case .blues: 195
        case .magentas: 255
        }
    }
}

/// Hue, saturation and lightness shifts within one section of the hue circle.
public struct HueSaturationRangeEdit: Codable, Sendable, Equatable {
    public var hue: Float = 0
    public var saturation: Float = 0
    public var lightness: Float = 0
    /// Angles in degrees: fade-in start, full-strength start, full-strength end, fade-out end.
    public var boundaries: SIMD4<Float>

    public init(_ range: HueSaturationRange) {
        let start = range.fadeInStart
        boundaries = SIMD4(start, Self.wrap(start + 30), Self.wrap(start + 60), Self.wrap(start + 90))
    }

    public var isIdentity: Bool { hue == 0 && saturation == 0 && lightness == 0 }

    /// A normalized start followed by clockwise distances from that start. Keep the raw angles for file round trips.
    package var relativeBoundaries: SIMD4<Float>? {
        guard boundaries.indices.allSatisfy({ boundaries[$0].isFinite }) else { return nil }
        func distance(to angle: Float) -> Float {
            let delta = angle - boundaries.x
            let wrapped = Self.wrap(delta)
            // A positive whole turn can mark the end of a full-circle band.
            return wrapped == 0 && delta > 0 ? 360 : wrapped
        }
        let bounds = SIMD4(Self.wrap(boundaries.x), distance(to: boundaries.y),
                           distance(to: boundaries.z), distance(to: boundaries.w))
        guard bounds.y <= bounds.z, bounds.z <= bounds.w else { return nil }
        return bounds
    }

    private static func wrap(_ degrees: Float) -> Float { degrees - 360 * floor(degrees / 360) }
}
