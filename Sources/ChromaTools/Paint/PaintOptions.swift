// CONTRACT. Fields listed here are a contract with the options bar (may add, never rename/remove).
import ChromaCore

public struct BrushSettings: Codable, Sendable, Equatable {
    /// Diameter in document pixels, 1…5000.
    public var diameter: Double = 30
    /// 0 = soft, 1 = hard edge.
    public var hardness: Double = 0.8
    /// Stroke opacity cap 0…1.
    public var opacity: Double = 1
    /// Per-dab paint amount 0…1.
    public var flow: Double = 1
    /// Dab spacing as a fraction of diameter (0.01…10).
    public var spacing: Double = 0.15
    /// Stroke smoothing 0…1 (lazy-mouse style).
    public var smoothing: Double = 0.1
    /// Tip angle (degrees, clockwise on the page because y points down) and roundness (0.01…1).
    public var angle: Double = 0
    public var roundness: Double = 1
    /// The tip's long axis turns to the direction the pen leans in. A mouse and an upright pen use `angle`.
    public var tiltControlsAngle = false
    /// The tip gets flatter as the pen leans over. A mouse and an upright pen use `roundness`.
    public var tiltControlsRoundness = false
    public var pressureControlsSize = true
    public var pressureControlsOpacity = false
    public var blendMode: BlendMode = .normal
    /// Airbrush: keeps depositing while the pointer rests.
    public var airbrush = false
    public init() {}
    public init(diameter: Double, hardness: Double, spacing: Double = 0.15) {
        self.diameter = diameter; self.hardness = hardness; self.spacing = spacing
    }
}

public enum EraserMode: String, Codable, Sendable, CaseIterable { case brush, pencil, block }
public enum ToneRange: String, Codable, Sendable, CaseIterable { case shadows, midtones, highlights }
public enum SpongeMode: String, Codable, Sendable, CaseIterable { case desaturate, saturate }
public enum GradientPreset: String, Codable, Sendable, CaseIterable {
    case foregroundToBackground, foregroundToTransparent, blackToWhite, custom
}

public enum HealingBrushMode: String, Codable, Sendable, CaseIterable { case normal, replace }
public enum PaintSampling: String, Codable, Sendable, CaseIterable { case continuous, once, backgroundSwatch }
public enum PaintLimits: String, Codable, Sendable, CaseIterable { case contiguous, discontiguous }

/// Options for a color-matched brush stroke.
public struct SampledBrushOptions: Codable, Sendable, Equatable {
    public var brush = BrushSettings(diameter: 50, hardness: 0.9)
    public var sampling: PaintSampling = .continuous
    public var limits: PaintLimits = .contiguous
    /// Maximum color difference, 0…100 percent.
    public var tolerance: Double = 30
    public init() {}
}

/// Mixer Brush combinations of Wet, Load and Mix.
public enum MixerBrushPreset: String, Sendable, CaseIterable {
    case custom, dry, dryLightLoad, moist, moistHeavyMix, wet, wetHeavyMix, veryWet, veryWetHeavyMix

    public var displayName: String {
        switch self {
        case .custom: "Custom"
        case .dry: "Dry"
        case .dryLightLoad: "Dry, Light Load"
        case .moist: "Moist"
        case .moistHeavyMix: "Moist, Heavy Mix"
        case .wet: "Wet"
        case .wetHeavyMix: "Wet, Heavy Mix"
        case .veryWet: "Very Wet"
        case .veryWetHeavyMix: "Very Wet, Heavy Mix"
        }
    }

    fileprivate var values: (wet: Double, load: Double, mix: Double)? {
        switch self {
        case .custom: nil
        case .dry: (0, 0.50, 0)
        case .dryLightLoad: (0, 0.10, 0)
        case .moist: (0.10, 0.50, 0.50)
        case .moistHeavyMix: (0.10, 0.50, 1)
        case .wet: (0.50, 0.50, 0.50)
        case .wetHeavyMix: (0.50, 0.50, 1)
        case .veryWet: (1, 0.50, 0.50)
        case .veryWetHeavyMix: (1, 0.50, 1)
        }
    }
}

/// Per-stroke Mixer Brush settings. Wet, Load, Mix and the tip's Flow are unit fractions.
public struct MixerBrushOptions: Codable, Sendable, Equatable {
    public var brush = BrushSettings(diameter: 40, hardness: 0.5)
    public var wet: Double = 0.5
    public var load: Double = 0.5
    public var mix: Double = 0.5
    public var loadAfterStroke = true
    public var cleanAfterStroke = true
    public var sampleAllLayers = false
    public init() {}

    public var preset: MixerBrushPreset {
        get {
            MixerBrushPreset.allCases.first {
                guard let values = $0.values else { return false }
                return wet == values.wet && load == values.load && mix == values.mix
            } ?? .custom
        }
        set {
            guard let values = newValue.values else { return }
            (wet, load, mix) = values
        }
    }
}

public struct PaintOptions: Codable, Sendable, Equatable {
    public var brush = BrushSettings()
    public var mixerBrush = MixerBrushOptions()
    public var pencil = BrushSettings(diameter: 1, hardness: 1, spacing: 0.05)
    public var eraser = BrushSettings()
    public var eraserMode: EraserMode = .brush
    public var cloneStamp = BrushSettings(diameter: 60, hardness: 0.5)
    public var cloneAligned = true
    public var cloneSampleAllLayers = false
    public var healing = BrushSettings(diameter: 40, hardness: 0.6)
    public var healingSampleAllLayers = false
    public var healingBrush = BrushSettings(diameter: 40, hardness: 0.6)
    public var healingBrushMode: HealingBrushMode = .normal
    public var healingBrushAligned = true
    public var healingBrushSampleAllLayers = false
    public var redEyePupilSize: Double = 0.5
    public var redEyeDarkenAmount: Double = 0.5
    public var patternStamp = BrushSettings(diameter: 60, hardness: 0.5)
    public var patternStampAligned = true
    public var colorReplacement = SampledBrushOptions()
    public var colorReplacementMode: BlendMode = .color
    public var colorReplacementAntiAlias = true
    public var backgroundEraser = SampledBrushOptions()
    public var backgroundEraserProtectForeground = false
    public var magicEraserTolerance: Double = 32 // 0…255
    public var magicEraserAntiAlias = true
    public var magicEraserContiguous = true
    public var magicEraserSampleAllLayers = false
    public var magicEraserOpacity: Double = 1
    /// Blur / Sharpen / Smudge.
    public var retouch = BrushSettings(diameter: 40, hardness: 0.5)
    public var retouchStrength: Double = 0.5
    public var retouchSampleAllLayers = false
    public var smudgeFingerPainting = false
    /// Dodge / Burn / Sponge.
    public var toning = BrushSettings(diameter: 60, hardness: 0.3)
    public var toneRange: ToneRange = .midtones
    public var toningExposure: Double = 0.5
    public var spongeMode: SpongeMode = .desaturate
    // Paint Bucket
    public var fillTolerance: Double = 32          // 0…255
    public var fillContiguous = true
    public var fillAntiAlias = true
    public var fillSampleAllLayers = false
    public var fillOpacity: Double = 1
    public var fillBlendMode: BlendMode = .normal
    // Gradient
    public var gradientPreset: GradientPreset = .foregroundToBackground
    public var customGradient = Gradient.blackWhite
    public var gradientStyle: GradientStyle = .linear
    public var gradientReverse = false
    public var gradientDither = true
    public var gradientOpacity: Double = 1
    public var gradientBlendMode: BlendMode = .normal
    // Eyedropper
    /// Square sample size in pixels: 1, 3, 5, 11, 31, 51, 101.
    public var eyedropperSampleSize: Int = 1
    public var eyedropperSampleAllLayers = true
    public init() {}
}
