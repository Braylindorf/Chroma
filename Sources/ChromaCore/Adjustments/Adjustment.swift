/// A curve control point, both coordinates 0…1.
public struct CurvePoint: Codable, Sendable, Equatable, Hashable {
    public var x: Float
    public var y: Float
    public init(_ x: Float, _ y: Float) { self.x = x; self.y = y }
    public static let identity: [CurvePoint] = [CurvePoint(0, 0), CurvePoint(1, 1)]
}

public struct BrightnessContrastParams: Codable, Sendable, Equatable {
    public var brightness: Float = 0   // −150…150
    public var contrast: Float = 0     // −50…100
    public var useLegacy = false
    private var earlierFormula: Bool?
    public init(brightness: Float = 0, contrast: Float = 0) { self.brightness = brightness; self.contrast = contrast }

    /// Uses other curves for Brightness and Contrast. Set on layers read from files that were drawn that way.
    public var usesEarlierFormula: Bool {
        get { earlierFormula == true }
        set { earlierFormula = newValue ? true : nil }
    }
}

public struct LevelsChannel: Codable, Sendable, Equatable {
    public var inputBlack: Float = 0    // 0…1
    public var inputWhite: Float = 1
    public var gamma: Float = 1         // 0.01…9.99
    public var outputBlack: Float = 0
    public var outputWhite: Float = 1
    public init() {}
    public var isIdentity: Bool { self == LevelsChannel() }
}
public struct LevelsParams: Codable, Sendable, Equatable {
    public var rgb = LevelsChannel()
    public var red = LevelsChannel()
    public var green = LevelsChannel()
    public var blue = LevelsChannel()
    public init() {}
}

public struct CurvesParams: Codable, Sendable, Equatable {
    public var rgb = CurvePoint.identity
    public var red = CurvePoint.identity
    public var green = CurvePoint.identity
    public var blue = CurvePoint.identity
    public init() {}
}

public struct ExposureParams: Codable, Sendable, Equatable {
    public var exposure: Float = 0      // stops, −20…20
    public var offset: Float = 0        // −0.5…0.5
    public var gamma: Float = 1         // 0.01…9.99
    /// The power that takes the document's encoded values to light. It follows the working profile, so it is set
    /// when the adjustment is applied (`Adjustment.resolved(for:)`) and never saved.
    package var toneGamma: Float = 2.2
    public init() {}

    private enum CodingKeys: String, CodingKey { case exposure, offset, gamma }
}

public struct VibranceParams: Codable, Sendable, Equatable {
    public var vibrance: Float = 0      // −100…100
    public var saturation: Float = 0    // −100…100
    // Older native documents can already declare adjustment-formulas for a different layer.
    // A missing per-layer marker must still select HSL in those files.
    private var linearLight: Bool? = true
    public init() {}

    /// Keeps HSL saturation on layers saved with the earlier drawing.
    public var usesEarlierFormula: Bool {
        get { linearLight != true }
        set { linearLight = newValue ? nil : true }
    }
}

public struct HueSaturationParams: Codable, Sendable, Equatable {
    public var hue: Float = 0           // −180…180
    public var saturation: Float = 0    // −100…100
    public var lightness: Float = 0     // −100…100
    /// Switching modes recalls the other set of sliders. Older files with only one set start both from it.
    public var colorize = false {
        didSet {
            guard colorize != oldValue else { return }
            let previous = SIMD3(hue, saturation, lightness)
            if let other = inactiveValues {
                (hue, saturation, lightness) = (other.x, other.y, other.z)
            }
            inactiveValues = previous
        }
    }
    package var inactiveValues: SIMD3<Float>?
    /// The optional 36-byte extension following the six hue ranges in a PSD.
    package var psdRangeData: [UInt8]?
    private var rangeEdits: [HueSaturationRange: HueSaturationRangeEdit]?
    public init() {}

    /// Keeps luma for Colorize, or applies Lightness after the other shifts and at most doubles Saturation.
    public var usesEarlierFormula = false

    private enum CodingKeys: String, CodingKey {
        case hue, saturation, lightness, colorize, inactiveValues, psdRangeData, earlierFormula
        case rangeEdits = "ranges"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hue = try values.decode(Float.self, forKey: .hue)
        saturation = try values.decode(Float.self, forKey: .saturation)
        lightness = try values.decode(Float.self, forKey: .lightness)
        colorize = try values.decode(Bool.self, forKey: .colorize)
        inactiveValues = try values.decodeIfPresent(SIMD3<Float>.self, forKey: .inactiveValues)
        psdRangeData = try values.decodeIfPresent([UInt8].self, forKey: .psdRangeData)
        if let psdRangeData, psdRangeData.count != 36 {
            throw DecodingError.dataCorruptedError(forKey: .psdRangeData, in: values, debugDescription: "Invalid Hue/Saturation extension")
        }
        // A file can already declare the current Master and range formulas but still use luma for Colorize.
        usesEarlierFormula = try values.decodeIfPresent(Bool.self, forKey: .earlierFormula) ?? colorize
        if let edits = try values.decodeIfPresent([HueSaturationRange: HueSaturationRangeEdit].self, forKey: .rangeEdits) {
            for (range, edit) in edits { self[range] = edit }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(hue, forKey: .hue)
        try values.encode(saturation, forKey: .saturation)
        try values.encode(lightness, forKey: .lightness)
        try values.encode(colorize, forKey: .colorize)
        try values.encodeIfPresent(inactiveValues, forKey: .inactiveValues)
        try values.encodeIfPresent(psdRangeData, forKey: .psdRangeData)
        try values.encodeIfPresent(rangeEdits, forKey: .rangeEdits)
        if colorize || usesEarlierFormula { try values.encode(usesEarlierFormula, forKey: .earlierFormula) }
    }

    /// Unedited ranges use their default boundaries and have zero shifts.
    public subscript(range: HueSaturationRange) -> HueSaturationRangeEdit {
        get { rangeEdits?[range] ?? HueSaturationRangeEdit(range) }
        set {
            if newValue == HueSaturationRangeEdit(range) {
                rangeEdits?[range] = nil
                if rangeEdits?.isEmpty == true { rangeEdits = nil }
            } else {
                if rangeEdits == nil { rangeEdits = [:] }
                rangeEdits?[range] = newValue
            }
        }
    }

    /// Whether the master and all applicable ranges have zero shifts.
    public var isIdentity: Bool {
        !colorize && hue == 0 && saturation == 0 && lightness == 0 && activeRanges.isEmpty
    }

    /// The shared CPU and Metal inputs, ordered around the hue circle.
    package var activeRanges: [(bounds: SIMD4<Float>, shift: SIMD3<Float>)] {
        guard !colorize, let rangeEdits, !rangeEdits.isEmpty else { return [] }
        return HueSaturationRange.allCases.compactMap { range in
            guard let edit = rangeEdits[range], !edit.isIdentity, let bounds = edit.relativeBoundaries else { return nil }
            return (bounds, SIMD3(edit.hue / 360, edit.saturation / 100, edit.lightness / 100))
        }
    }
}

public struct ColorBalanceParams: Codable, Sendable, Equatable {
    /// Each component −100…100: x = cyan↔red, y = magenta↔green, z = yellow↔blue.
    public var shadows = SIMD3<Float>(0, 0, 0)
    public var midtones = SIMD3<Float>(0, 0, 0)
    public var highlights = SIMD3<Float>(0, 0, 0)
    public var preserveLuminosity = true
    public init() {}
}

public struct BlackWhiteParams: Codable, Sendable, Equatable {
    public var reds: Float = 40, yellows: Float = 60, greens: Float = 40
    public var cyans: Float = 60, blues: Float = 20, magentas: Float = 80   // −200…300 (%)
    /// The color applied to the image. A nil tint always renders neutral gray.
    public var tint: RGBA?
    /// The swatch retained while Tint is off. Older documents have only the active tint.
    package var inactiveTint: RGBA?
    public init() {}

    package var tintEnabled: Bool {
        get { tint != nil }
        set {
            guard newValue != tintEnabled else { return }
            if newValue {
                tint = inactiveTint ?? RGBA(r: 0.88, g: 0.75, b: 0.55)
                inactiveTint = nil
            } else {
                inactiveTint = tint
                tint = nil
            }
        }
    }
}

public struct PhotoFilterParams: Codable, Sendable, Equatable {
    public var color = RGBA(r: 0.925, g: 0.541, b: 0)   // Warming filter (85)
    public var density: Float = 25                       // 0…100
    public var preserveLuminosity = true
    public init() {}
}

public struct ChannelMixerParams: Codable, Sendable, Equatable {
    /// Output channel rows: (from red %, from green %, from blue %, constant %), each −200…200.
    public var red = SIMD4<Float>(100, 0, 0, 0)
    public var green = SIMD4<Float>(0, 100, 0, 0)
    public var blue = SIMD4<Float>(0, 0, 100, 0)
    public var monochrome = false
    public init() {}
}

public struct GradientMapParams: Codable, Sendable, Equatable {
    public var gradient = Gradient.blackWhite
    public var reverse = false
    public var dither = false
    public init() {}
}

public struct SelectiveColorParams: Codable, Sendable, Equatable {
    /// For each color range: (cyan, magenta, yellow, black) adjustments −100…100.
    public var ranges: [SelectiveColorRange: SIMD4<Float>] = [:]
    public var absolute = false
    private var earlierFormula: Bool?
    public init() {}

    /// Combines Black with the other inks the opposite way. Set on layers read from files that were drawn that way.
    public var usesEarlierFormula: Bool {
        get { earlierFormula == true }
        set { earlierFormula = newValue ? true : nil }
    }
}
public enum SelectiveColorRange: String, Codable, Sendable, CaseIterable {
    case reds, yellows, greens, cyans, blues, magentas, whites, neutrals, blacks
}

/// An image adjustment: used by adjustment layers (non-destructive) and Image ▸ Adjustments (destructive).
public enum Adjustment: Codable, Sendable, Equatable {
    case brightnessContrast(BrightnessContrastParams)
    case levels(LevelsParams)
    case curves(CurvesParams)
    case exposure(ExposureParams)
    case vibrance(VibranceParams)
    case hueSaturation(HueSaturationParams)
    case colorBalance(ColorBalanceParams)
    case blackAndWhite(BlackWhiteParams)
    case photoFilter(PhotoFilterParams)
    case channelMixer(ChannelMixerParams)
    case selectiveColor(SelectiveColorParams)
    case invert
    case posterize(levels: Int)          // 2…255
    case threshold(level: Float)         // 0…1
    case gradientMap(GradientMapParams)
    case desaturate

    public var kind: AdjustmentKind {
        switch self {
        case .brightnessContrast: .brightnessContrast
        case .levels: .levels
        case .curves: .curves
        case .exposure: .exposure
        case .vibrance: .vibrance
        case .hueSaturation: .hueSaturation
        case .colorBalance: .colorBalance
        case .blackAndWhite: .blackAndWhite
        case .photoFilter: .photoFilter
        case .channelMixer: .channelMixer
        case .selectiveColor: .selectiveColor
        case .invert: .invert
        case .posterize: .posterize
        case .threshold: .threshold
        case .gradientMap: .gradientMap
        case .desaturate: .desaturate
        }
    }
}

extension Adjustment {
    /// Whether the settings look different under the earlier formula of their kind.
    package var dependsOnFormula: Bool {
        switch self {
        case .vibrance(let p): p.vibrance > 0 || p.saturation != 0
        case .brightnessContrast(let p): !p.useLegacy && (p.brightness != 0 || p.contrast != 0)
        case .hueSaturation(let p):
            p.colorize ? abs(p.lightness) != 100
                : p.lightness != 0 || p.saturation > 0 || p.activeRanges.contains { $0.shift.z != 0 || $0.shift.y > 0 }
        case .selectiveColor(let p): p.ranges.values.contains { $0.w != 0 && ($0.x != 0 || $0.y != 0 || $0.z != 0) }
        default: false
        }
    }

    package var usesEarlierFormula: Bool {
        get {
            switch self {
            case .vibrance(let p): p.usesEarlierFormula
            case .brightnessContrast(let p): p.usesEarlierFormula
            case .hueSaturation(let p): p.usesEarlierFormula
            case .selectiveColor(let p): p.usesEarlierFormula
            default: false
            }
        }
        set {
            switch self {
            case .vibrance(var p):
                p.usesEarlierFormula = newValue
                self = .vibrance(p)
            case .brightnessContrast(var p):
                p.usesEarlierFormula = newValue
                self = .brightnessContrast(p)
            case .hueSaturation(var p):
                p.usesEarlierFormula = newValue
                self = .hueSaturation(p)
            case .selectiveColor(var p):
                p.usesEarlierFormula = newValue
                self = .selectiveColor(p)
            default: break
            }
        }
    }
}

public enum AdjustmentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case brightnessContrast, levels, curves, exposure
    case vibrance, hueSaturation, colorBalance, blackAndWhite, photoFilter, channelMixer, selectiveColor
    case invert, posterize, threshold, gradientMap
    case desaturate

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .brightnessContrast: "Brightness/Contrast"
        case .levels: "Levels"
        case .curves: "Curves"
        case .exposure: "Exposure"
        case .vibrance: "Vibrance"
        case .hueSaturation: "Hue/Saturation"
        case .colorBalance: "Color Balance"
        case .blackAndWhite: "Black & White"
        case .photoFilter: "Photo Filter"
        case .channelMixer: "Channel Mixer"
        case .selectiveColor: "Selective Color"
        case .invert: "Invert"
        case .posterize: "Posterize"
        case .threshold: "Threshold"
        case .gradientMap: "Gradient Map"
        case .desaturate: "Desaturate"
        }
    }

    /// Menu groups, in menu order.
    public static let menuSections: [[AdjustmentKind]] = [
        [.brightnessContrast, .levels, .curves, .exposure],
        [.vibrance, .hueSaturation, .colorBalance, .blackAndWhite, .photoFilter, .channelMixer, .selectiveColor],
        [.invert, .posterize, .threshold, .gradientMap],
        [.desaturate],
    ]

    /// Kinds that have no parameters (applied immediately, no dialog).
    public var isParameterless: Bool { self == .invert || self == .desaturate }

    /// Whether this kind can be an adjustment layer (Desaturate only edits pixels).
    public var supportsLayer: Bool { self != .desaturate }

    public var defaultValue: Adjustment {
        switch self {
        case .brightnessContrast: .brightnessContrast(.init())
        case .levels: .levels(.init())
        case .curves: .curves(.init())
        case .exposure: .exposure(.init())
        case .vibrance: .vibrance(.init())
        case .hueSaturation: .hueSaturation(.init())
        case .colorBalance: .colorBalance(.init())
        case .blackAndWhite: .blackAndWhite(.init())
        case .photoFilter: .photoFilter(.init())
        case .channelMixer: .channelMixer(.init())
        case .selectiveColor: .selectiveColor(.init())
        case .invert: .invert
        case .posterize: .posterize(levels: 4)
        case .threshold: .threshold(level: 0.5)
        case .gradientMap: .gradientMap(.init())
        case .desaturate: .desaturate
        }
    }
}

extension Adjustment {
    /// Converts authored paint carried by an adjustment.
    package func mappingColors(_ color: (RGBA) throws -> RGBA) rethrows -> Adjustment {
        switch self {
        case .blackAndWhite(var value):
            value.tint = try value.tint.map(color)
            value.inactiveTint = try value.inactiveTint.map(color)
            return .blackAndWhite(value)
        case .photoFilter(var value):
            value.color = try color(value.color)
            return .photoFilter(value)
        case .gradientMap(var value):
            value.gradient = try value.gradient.mappingColors(color)
            return .gradientMap(value)
        default:
            return self
        }
    }

    /// The adjustment as it acts on pixels encoded in `profile`. Exposure multiplies light, so it needs the
    /// profile's tone response; every other adjustment works on the encoded values alone.
    public func resolved(for profile: WorkingColorProfile) -> Adjustment {
        guard case .exposure(var p) = self, p.toneGamma != profile.toneGamma else { return self }
        p.toneGamma = profile.toneGamma
        return .exposure(p)
    }
}
