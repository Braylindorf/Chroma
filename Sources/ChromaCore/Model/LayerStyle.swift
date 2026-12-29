// CONTRACT. Layer effects ("fx"). The compositor renders them,
// the Layer Style dialog edits them, ChromaIO persists them in .chroma and object-based PSD effects.
// Units: sizes/distances in document pixels, angles in degrees (0 = light from
// the right, counter-clockwise, 120 = upper left), percentages as 0…1 fractions.

/// Contour shape used by glows, shadows and bevels (the "Contour" presets).
public enum EffectContour: String, Codable, Sendable, CaseIterable {
    case linear, cone, coneInverted, cove, gaussian, halfRound, ring, rollingSlope, sawtooth
}

public enum GlowTechnique: String, Codable, Sendable, CaseIterable { case softer, precise }
public enum GlowSource: String, Codable, Sendable, CaseIterable { case center, edge }
public enum BevelStyle: String, Codable, Sendable, CaseIterable { case outerBevel, innerBevel, emboss, pillowEmboss, strokeEmboss }
public enum BevelTechnique: String, Codable, Sendable, CaseIterable { case smooth, chiselHard, chiselSoft }
public enum BevelDirection: String, Codable, Sendable, CaseIterable { case up, down }

public struct DropShadowEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .multiply
    public var color = RGBA.black
    public var opacity: Float = 0.75
    public var angle: Double = 120
    public var useGlobalLight = true
    public var distance: Double = 5
    /// 0…1 ("Spread" %).
    public var spread: Double = 0
    public var size: Double = 5
    public var contour: EffectContour = .linear
    public var antiAliased = false
    /// 0…1.
    public var noise: Double = 0
    /// Layer knocks out its own drop shadow (shadow hidden under transparent fill).
    public var layerKnocksOut = true
    public init() {}
}

public struct InnerShadowEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .multiply
    public var color = RGBA.black
    public var opacity: Float = 0.75
    public var angle: Double = 120
    public var useGlobalLight = true
    public var distance: Double = 5
    /// 0…1 ("Choke" %).
    public var choke: Double = 0
    public var size: Double = 5
    public var contour: EffectContour = .linear
    public var antiAliased = false
    public var noise: Double = 0
    public init() {}
}

public struct OuterGlowEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .screen
    public var color = RGBA(r: 1, g: 1, b: 190.0 / 255)
    /// When set, the glow uses this gradient instead of `color`.
    public var gradient: Gradient? = nil
    public var opacity: Float = 0.75
    public var noise: Double = 0
    public var technique: GlowTechnique = .softer
    public var spread: Double = 0
    public var size: Double = 5
    public var contour: EffectContour = .linear
    public var antiAliased = false
    /// 0…1.
    public var range: Double = 0.5
    public var jitter: Double = 0
    public init() {}
}

public struct InnerGlowEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .screen
    public var color = RGBA(r: 1, g: 1, b: 190.0 / 255)
    public var gradient: Gradient? = nil
    public var opacity: Float = 0.75
    public var noise: Double = 0
    public var technique: GlowTechnique = .softer
    public var source: GlowSource = .edge
    public var choke: Double = 0
    public var size: Double = 5
    public var contour: EffectContour = .linear
    public var antiAliased = false
    public var range: Double = 0.5
    public var jitter: Double = 0
    public init() {}
}

public struct BevelEmbossEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var style: BevelStyle = .innerBevel
    public var technique: BevelTechnique = .smooth
    /// 0.01…10 ("Depth" 1…1000 %).
    public var depth: Double = 1
    public var direction: BevelDirection = .up
    public var size: Double = 5
    public var soften: Double = 0
    public var angle: Double = 120
    public var altitude: Double = 30
    public var useGlobalLight = true
    public var glossContour: EffectContour = .linear
    public var antiAliased = false
    public var highlightMode: BlendMode = .screen
    public var highlightColor = RGBA.white
    public var highlightOpacity: Float = 0.75
    public var shadowMode: BlendMode = .multiply
    public var shadowColor = RGBA.black
    public var shadowOpacity: Float = 0.75
    public init() {}
}

public struct SatinEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .multiply
    public var color = RGBA.black
    public var opacity: Float = 0.5
    public var angle: Double = 19
    public var distance: Double = 11
    public var size: Double = 14
    public var contour: EffectContour = .gaussian
    public var antiAliased = true
    public var invert = true
    public init() {}
}

public struct ColorOverlayEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .normal
    public var color = RGBA(r: 1, g: 0, b: 0)
    public var opacity: Float = 1
    public init() {}
}

public struct GradientOverlayEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .normal
    public var opacity: Float = 1
    public var gradient = Gradient.blackWhite
    public var reverse = false
    public var style: GradientStyle = .linear {
        didSet { if style != .linear { usesPixelLine = nil } }
    }
    /// Match the pixel endpoints of a linear gradient imported from PSD.
    package var usesPixelLine: Bool?
    public var alignWithLayer = true
    public var angle: Double = 90
    /// 0.1…1.5 ("Scale" 10…150 %).
    public var scale: Double = 1
    public var dither = false
    public init() {}
}

/// A periodic image composited inside the layer's coverage, below the other effects there.
public struct PatternOverlayEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var blendMode: BlendMode = .normal
    public var opacity: Float = 1
    public var fill: PatternFill

    public var pattern: Pattern {
        get { fill.pattern }
        set { fill.pattern = newValue }
    }

    /// 0.01…10 (1…1000%).
    public var scale: Double {
        get { fill.scale }
        set { fill.scale = newValue }
    }

    public var angle: Double {
        get { fill.angle }
        set { fill.angle = newValue }
    }

    public var offset: SIMD2<Double> {
        get { fill.offset }
        set { fill.offset = newValue }
    }

    public var linkWithLayer: Bool {
        get { fill.linkWithLayer }
        set { fill.linkWithLayer = newValue }
    }

    public init(fill: PatternFill) {
        self.fill = fill
    }

    public init(pattern: Pattern, scale: Double = 1, angle: Double = 0,
                offset: SIMD2<Double> = .zero, linkWithLayer: Bool = true) {
        self.init(fill: PatternFill(pattern: pattern, scale: scale, angle: angle,
                                    offset: offset, linkWithLayer: linkWithLayer))
    }

    package var isValid: Bool { (0...1).contains(opacity) && fill.isValid }

    package func dissolveSeed(for layer: LayerID) -> UInt32 {
        // Matches the pattern effect's slot in the style shader.
        BlendMath.dissolveSeed(layer) ^ (9 &* 0x9e3779b9)
    }
}

public struct StrokeEffect: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var size: Double = 3
    public var position: StrokeAlignment = .outside
    public var blendMode: BlendMode = .normal
    public var opacity: Float = 1
    public var color = RGBA.black
    /// When set, the stroke is filled with this gradient instead of `color`.
    public var gradient: Gradient? = nil
    public var gradientStyle: GradientStyle = .linear
    public var gradientAngle: Double = 90
    public init() {}
}

/// All effects on one layer. A nil effect is absent; a present one can be toggled with `isEnabled`.
public struct LayerStyle: Codable, Sendable, Equatable {
    /// Missing in documents that use binary silhouettes and Gaussian effect masks.
    package var usesCoverageDrawing: Bool? = true

    /// Master switch (eye next to "Effects" in the Layers panel).
    public var isEnabled = true
    public var dropShadow: DropShadowEffect?
    public var innerShadow: InnerShadowEffect?
    public var outerGlow: OuterGlowEffect?
    public var innerGlow: InnerGlowEffect?
    public var bevelEmboss: BevelEmbossEffect?
    public var satin: SatinEffect?
    public var colorOverlay: ColorOverlayEffect?
    public var gradientOverlay: GradientOverlayEffect?
    public var stroke: StrokeEffect?
    public var patternOverlay: PatternOverlayEffect?

    public init() {}

    /// True when no effect is present.
    public var isEmpty: Bool {
        dropShadow == nil && innerShadow == nil && outerGlow == nil && innerGlow == nil && bevelEmboss == nil
            && satin == nil && colorOverlay == nil && gradientOverlay == nil && stroke == nil && patternOverlay == nil
    }
    /// True when at least one present effect is enabled and the master switch is on.
    public var hasVisibleEffects: Bool {
        guard isEnabled else { return false }
        return dropShadow?.isEnabled == true || innerShadow?.isEnabled == true || outerGlow?.isEnabled == true
            || innerGlow?.isEnabled == true || bevelEmboss?.isEnabled == true || satin?.isEnabled == true
            || colorOverlay?.isEnabled == true || gradientOverlay?.isEnabled == true || stroke?.isEnabled == true || patternOverlay?.isEnabled == true
    }

    /// Whether the bevel is drawn. Stroke Emboss shapes the stroke and has nothing to shape without one.
    package var drawsBevel: Bool {
        guard isEnabled, let bevelEmboss, bevelEmboss.isEnabled else { return false }
        return bevelEmboss.style != .strokeEmboss || stroke?.isEnabled == true
    }
    package var drawsPattern: Bool { isEnabled && patternOverlay?.isEnabled == true && patternOverlay?.isValid == true }
    /// Whether the renderers draw any effect. It decides whether the layer is composited with its effects, which apply Fill
    /// to the content alone and keep a group and its knockout apart from what is below, or as if it had none.
    package var drawsEffects: Bool {
        guard isEnabled else { return false }
        return dropShadow?.isEnabled == true || innerShadow?.isEnabled == true || outerGlow?.isEnabled == true
            || innerGlow?.isEnabled == true || satin?.isEnabled == true || colorOverlay?.isEnabled == true
            || gradientOverlay?.isEnabled == true || stroke?.isEnabled == true || drawsBevel || drawsPattern
    }

    /// Whether an effect is drawn that a layer can blend together with its content. Inner Shadow, Bevel & Emboss and Stroke
    /// always lie on top.
    package var drawsInteriorEffects: Bool {
        isEnabled && (drawsPattern || gradientOverlay?.isEnabled == true || colorOverlay?.isEnabled == true || satin?.isEnabled == true
            || innerGlow?.isEnabled == true)
    }

    /// Whether an effect is drawn whose look depends on how opaque the layer's shape is, and not only on where the shape is.
    package var followsShapeOpacity: Bool {
        func shows(_ isOn: Bool?, _ opacity: Float?) -> Bool { isOn == true && (opacity ?? 0) > 0 }
        return isEnabled && (shows(dropShadow?.isEnabled, dropShadow?.opacity) || shows(innerShadow?.isEnabled, innerShadow?.opacity)
            || shows(outerGlow?.isEnabled, outerGlow?.opacity) || shows(innerGlow?.isEnabled, innerGlow?.opacity)
            || shows(satin?.isEnabled, satin?.opacity) || shows(stroke?.isEnabled, stroke?.opacity)
            || shows(drawsBevel, bevelEmboss.map { max($0.highlightOpacity, $0.shadowOpacity) }))
    }

    /// Whether an effect inside the layer's shape has a blend mode, so that it looks different on a faded content.
    package var blendsInside: Bool {
        guard isEnabled else { return false }
        func blends(_ isOn: Bool?, _ modes: BlendMode?...) -> Bool { isOn == true && modes.contains { $0 != nil && $0 != .normal } }
        return blends(patternOverlay?.isEnabled, patternOverlay?.blendMode) || blends(gradientOverlay?.isEnabled, gradientOverlay?.blendMode)
            || blends(colorOverlay?.isEnabled, colorOverlay?.blendMode) || blends(satin?.isEnabled, satin?.blendMode)
            || blends(innerGlow?.isEnabled, innerGlow?.blendMode) || blends(innerShadow?.isEnabled, innerShadow?.blendMode)
            || blends(drawsBevel, bevelEmboss?.highlightMode, bevelEmboss?.shadowMode) || blends(stroke?.isEnabled, stroke?.blendMode)
    }

    /// Whether an enabled effect uses one of the eight blend modes whose opacity scales the source color inside the blend.
    package var scalesEffectOpacity: Bool {
        guard isEnabled else { return false }
        func scales(_ isOn: Bool?, _ modes: BlendMode?...) -> Bool {
            isOn == true && modes.contains { $0?.scalesEffectOpacity == true }
        }
        return scales(dropShadow?.isEnabled, dropShadow?.blendMode)
            || scales(innerShadow?.isEnabled, innerShadow?.blendMode)
            || scales(outerGlow?.isEnabled, outerGlow?.blendMode)
            || scales(innerGlow?.isEnabled, innerGlow?.blendMode)
            || scales(satin?.isEnabled, satin?.blendMode)
            || scales(colorOverlay?.isEnabled, colorOverlay?.blendMode)
            || scales(gradientOverlay?.isEnabled, gradientOverlay?.blendMode)
            || scales(drawsPattern, patternOverlay?.blendMode)
            || scales(drawsBevel, bevelEmboss?.highlightMode, bevelEmboss?.shadowMode)
            || scales(stroke?.isEnabled, stroke?.blendMode)
    }

    package func mappingColors(_ color: (RGBA) throws -> RGBA) rethrows -> LayerStyle {
        var style = self
        func apply<Effect, Value>(_ effect: inout Effect?, _ field: WritableKeyPath<Effect, Value>,
                                  _ convert: (Value) throws -> Value) rethrows {
            if let value = effect?[keyPath: field] { effect?[keyPath: field] = try convert(value) }
        }

        try apply(&style.dropShadow, \.color, color)
        try apply(&style.innerShadow, \.color, color)
        try apply(&style.outerGlow, \.color, color)
        try apply(&style.outerGlow, \.gradient) { try $0.map { try $0.mappingColors(color) } }
        try apply(&style.innerGlow, \.color, color)
        try apply(&style.innerGlow, \.gradient) { try $0.map { try $0.mappingColors(color) } }
        try apply(&style.bevelEmboss, \.highlightColor, color)
        try apply(&style.bevelEmboss, \.shadowColor, color)
        try apply(&style.satin, \.color, color)
        try apply(&style.colorOverlay, \.color, color)
        try apply(&style.gradientOverlay, \.gradient) { try $0.mappingColors(color) }
        try apply(&style.stroke, \.color, color)
        try apply(&style.stroke, \.gradient) { try $0.map { try $0.mappingColors(color) } }
        return style
    }

    /// How far (px) effects can paint outside the layer's own pixels — the compositor pads by this.
    public var maxExtent: Double {
        var e = 0.0
        if let d = dropShadow, d.isEnabled { e = max(e, d.distance + d.size * (1 + d.spread)) }
        if let g = outerGlow, g.isEnabled { e = max(e, g.size * (1 + g.spread)) }
        if let s = stroke, s.isEnabled, s.position != .inside { e = max(e, s.size) }
        if let b = bevelEmboss, b.isEnabled, b.style == .outerBevel || b.style == .emboss || b.style == .pillowEmboss { e = max(e, b.size) }
        return e.rounded(.up) + 2
    }
}

/// Document-wide light used by effects whose `useGlobalLight` is on.
public struct GlobalLight: Codable, Sendable, Equatable {
    public var angle: Double = 120
    public var altitude: Double = 30
    public init() {}
}
