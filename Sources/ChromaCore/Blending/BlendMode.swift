/// Layer blend modes. `shaderIndex` is the stable integer passed to Metal
/// shaders and written to native files; never renumber existing cases.
public enum BlendMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case passThrough        // groups only
    case normal, dissolve
    case darken, multiply, colorBurn, linearBurn, darkerColor
    case lighten, screen, colorDodge, linearDodge, lighterColor
    case overlay, softLight, hardLight, vividLight, linearLight, pinLight, hardMix
    case difference, exclusion, subtract, divide
    case hue, saturation, color, luminosity

    public var id: String { rawValue }

    public var shaderIndex: Int32 {
        switch self {
        case .passThrough: 0
        case .normal: 1
        case .dissolve: 2
        case .darken: 3
        case .multiply: 4
        case .colorBurn: 5
        case .linearBurn: 6
        case .darkerColor: 7
        case .lighten: 8
        case .screen: 9
        case .colorDodge: 10
        case .linearDodge: 11
        case .lighterColor: 12
        case .overlay: 13
        case .softLight: 14
        case .hardLight: 15
        case .vividLight: 16
        case .linearLight: 17
        case .pinLight: 18
        case .hardMix: 19
        case .difference: 20
        case .exclusion: 21
        case .subtract: 22
        case .divide: 23
        case .hue: 24
        case .saturation: 25
        case .color: 26
        case .luminosity: 27
        }
    }

    /// The source color that leaves the backdrop alone, for the modes whose Fill moves the source toward it. Fill is
    /// extra opacity in every other mode, where this is nil.
    package var fillNeutral: Float? {
        switch self {
        case .colorBurn, .linearBurn: 1
        case .colorDodge, .linearDodge: 0
        case .vividLight: 0.5
        default: nil
        }
    }

    /// The neutral source color for the modes whose layer-effect opacity scales the source inside the blend.
    /// Hard Mix uses its own fill-scaled threshold; all other modes fade linearly after blending.
    package var effectFillNeutral: Float? {
        switch self {
        case .colorBurn, .linearBurn: 1
        case .colorDodge, .linearDodge, .difference: 0
        case .vividLight, .linearLight: 0.5
        default: nil
        }
    }

    /// Whether a layer effect's opacity scales the blend itself rather than fading the full-strength result.
    package var scalesEffectOpacity: Bool { effectFillNeutral != nil || self == .hardMix }

    public var displayName: String {
        switch self {
        case .passThrough: "Pass Through"
        case .normal: "Normal"
        case .dissolve: "Dissolve"
        case .darken: "Darken"
        case .multiply: "Multiply"
        case .colorBurn: "Color Burn"
        case .linearBurn: "Linear Burn"
        case .darkerColor: "Darker Color"
        case .lighten: "Lighten"
        case .screen: "Screen"
        case .colorDodge: "Color Dodge"
        case .linearDodge: "Linear Dodge (Add)"
        case .lighterColor: "Lighter Color"
        case .overlay: "Overlay"
        case .softLight: "Soft Light"
        case .hardLight: "Hard Light"
        case .vividLight: "Vivid Light"
        case .linearLight: "Linear Light"
        case .pinLight: "Pin Light"
        case .hardMix: "Hard Mix"
        case .difference: "Difference"
        case .exclusion: "Exclusion"
        case .subtract: "Subtract"
        case .divide: "Divide"
        case .hue: "Hue"
        case .saturation: "Saturation"
        case .color: "Color"
        case .luminosity: "Luminosity"
        }
    }

    /// Menu sections in display order (separators between groups). Excludes pass-through.
    public static let menuSections: [[BlendMode]] = [
        [.normal, .dissolve],
        [.darken, .multiply, .colorBurn, .linearBurn, .darkerColor],
        [.lighten, .screen, .colorDodge, .linearDodge, .lighterColor],
        [.overlay, .softLight, .hardLight, .vividLight, .linearLight, .pinLight, .hardMix],
        [.difference, .exclusion, .subtract, .divide],
        [.hue, .saturation, .color, .luminosity],
    ]
}
