import ChromaCore
import Foundation

/// What the shader draws for an effect. The parameters hold the effects in drawing order. A bevel has independently
/// blended light and shade.
enum StyleEffectKind: Int32 {
    case dropShadow, outerGlow, innerShadow, innerGlow, satin, colorOverlay, gradientOverlay, bevel, stroke, patternOverlay
}

/// Matches StyleEffect in Metal. Fields shared by several kinds have the same units.
struct StyleEffect {
    static let pixelLine: UInt32 = 2048

    var color: SIMD4<Float>
    var shade: SIMD4<Float> = .zero
    var offset: SIMD2<Float> = .zero
    var light: SIMD2<Float> = .zero
    var geometry: SIMD4<Float> = .zero // size, spread/choke or bevel soften, range or altitude, jitter or depth
    var gradient: SIMD4<Float> = .zero // direction x/y, scale, stroke outset (pixelLine: half-axis and midpoint)
    var opacity: Float
    var shadeOpacity: Float = 0
    var noise: Float = 0
    var kind: Int32
    var mode: Int32
    var shadeMode: Int32 = 0
    var flags: UInt32 = 0
    var technique: Int32 = 0
    var position: Int32 = 0
    var slice: Int32 = -1
    var contour: Int32 = 0
    var gradientIndex: Int32 = -1
    var gradientStyle: Int32 = 0

    init(_ kind: StyleEffectKind, _ color: RGBA, _ mode: BlendMode, _ opacity: Float) {
        self.kind = kind.rawValue
        self.color = color.simd
        self.mode = mode.shaderIndex
        self.opacity = clamp(opacity, 0, 1)
    }

    var effect: StyleEffectKind? { StyleEffectKind(rawValue: kind) }
    var isBelowContent: Bool { effect == .dropShadow || effect == .outerGlow }
    /// One of the effects that `Layer.blendsInteriorEffectsAsGroup` blends together with the content.
    var isInterior: Bool {
        switch effect {
        case .patternOverlay, .gradientOverlay, .colorOverlay, .satin, .innerGlow: true
        default: false
        }
    }
    var usesCoverage: Bool { flags & 256 != 0 }
    var coverageDistance: Bool { usesCoverage && technique != 1 }
    var morphology: Float {
        switch effect {
        case .dropShadow, .outerGlow: geometry.x * geometry.y
        case .innerShadow, .innerGlow: -geometry.x * geometry.y
        default: 0
        }
    }
    var blurRadius: Float {
        switch effect {
        case .dropShadow, .innerShadow, .outerGlow, .innerGlow: geometry.x * (1 - geometry.y)
        case .satin: geometry.x
        case .bevel: geometry.y
        default: 0
        }
    }
    var distanceRadius: Float {
        switch effect {
        case .stroke: geometry.x + 1
        case .bevel: geometry.x + 2
        case .innerGlow, .outerGlow: technique == 1 ? geometry.x + 1 : abs(morphology) + (morphology != 0 ? 1 : 0)
        default: abs(morphology) + (morphology != 0 ? 1 : 0)
        }
    }
    /// Maximum distance from an output pixel to any alpha sample it can depend on.
    var padding: Int {
        guard slice >= 0 else { return 0 }
        // Stroke stores its inside/outside widths in offset. The distance radius
        // already covers both, and the stroke samples the field without translating it.
        let shift = effect == .stroke && usesCoverage ? 0 : max(abs(offset.x), abs(offset.y))
        let filter = (technique == 1 && (effect == .innerGlow || effect == .outerGlow)) ? 0 : blurRadius
        return Int(ceil(distanceRadius + shift + ceil(filter))) + 3
    }
}

struct LayerStyleParameters {
    let style: LayerStyle
    let light: GlobalLight
    let factor: Int
    private(set) var effects: [StyleEffect] = []
    private(set) var gradients: [SIMD4<Float>] = []
    private(set) var sliceCount = 0
    private(set) var pattern: PatternFill?

    var padding: Int { max((Self.extent(style) + factor - 1) / factor, effects.map(\.padding).max() ?? 0) }
    var needsAlignedBounds: Bool { effects.contains { $0.gradientIndex >= 0 && $0.flags & 32 != 0 } }

    init(_ style: LayerStyle, light: GlobalLight, factor: Int = 1) {
        self.style = style
        self.light = light
        self.factor = factor
        guard style.isEnabled else { return }

        // Inside the layer, from the bottom of the Layer Style dialog's list to its top.
        if style.drawsPattern, let overlay = style.patternOverlay {
            pattern = overlay.fill
            add(StyleEffect(.patternOverlay, .clear, overlay.blendMode, overlay.opacity))
        }
        if let g = style.gradientOverlay, g.isEnabled {
            var fx = StyleEffect(.gradientOverlay, .clear, g.blendMode, g.opacity)
            fx.flags = (g.reverse ? 16 : 0) | (g.alignWithLayer ? 32 : 0) | (g.dither ? 64 : 0)
            if g.style == .linear, g.usesPixelLine == true { fx.flags |= StyleEffect.pixelLine }
            fx.gradientStyle = Self.index(g.style, in: GradientStyle.allCases)
            let direction = Self.direction(g.angle)
            fx.gradient = SIMD4(direction.x, direction.y, max(0.01, Self.pixels(g.scale)), 0)
            add(fx, gradient: g.gradient)
        }
        if let c = style.colorOverlay, c.isEnabled {
            add(StyleEffect(.colorOverlay, c.color, c.blendMode, c.opacity))
        }
        if let s = style.satin, s.isEnabled {
            var fx = StyleEffect(.satin, s.color, s.blendMode, s.opacity)
            fx.offset = Self.direction(s.angle) * Self.pixels(s.distance)
            fx.geometry.x = Self.pixels(s.size)
            fx.flags = s.invert ? 8 : 0
            add(fx, contour: s.contour, antialias: s.antiAliased)
        }
        if let g = style.innerGlow, g.isEnabled {
            var fx = StyleEffect(.innerGlow, g.color, g.blendMode, g.opacity)
            fx.technique = g.technique == .precise ? 1 : 0
            fx.flags = g.source == .center ? 4 : 0
            fx.geometry = SIMD4(Self.pixels(g.size), Self.fraction(g.choke), Self.fraction(g.range), Self.fraction(g.jitter))
            add(fx, contour: g.contour, antialias: g.antiAliased, noise: g.noise, gradient: g.gradient)
        }
        if let d = style.innerShadow, d.isEnabled {
            var fx = StyleEffect(.innerShadow, d.color, d.blendMode, d.opacity)
            fx.offset = -Self.direction(d.useGlobalLight ? light.angle : d.angle) * Self.pixels(d.distance)
            fx.geometry = SIMD4(Self.pixels(d.size), Self.fraction(d.choke), 0, 0)
            add(fx, contour: d.contour, antialias: d.antiAliased, noise: d.noise)
        }
        // Resolve the interior opacity before knocking the shape out of
        // shadows and glows. An opaque overlay can cover a faded fill.
        if let d = style.dropShadow, d.isEnabled {
            var fx = StyleEffect(.dropShadow, d.color, d.blendMode, d.opacity)
            fx.offset = -Self.direction(d.useGlobalLight ? light.angle : d.angle) * Self.pixels(d.distance)
            fx.geometry = SIMD4(Self.pixels(d.size), Self.fraction(d.spread), 0, 0)
            fx.flags = d.layerKnocksOut ? 2 : 0
            add(fx, contour: d.contour, antialias: d.antiAliased, noise: d.noise)
        }
        if let g = style.outerGlow, g.isEnabled {
            var fx = StyleEffect(.outerGlow, g.color, g.blendMode, g.opacity)
            fx.technique = g.technique == .precise ? 1 : 0
            fx.geometry = SIMD4(Self.pixels(g.size), Self.fraction(g.spread), Self.fraction(g.range), Self.fraction(g.jitter))
            add(fx, contour: g.contour, antialias: g.antiAliased, noise: g.noise, gradient: g.gradient)
        }
        if style.drawsBevel, let b = style.bevelEmboss {
            var fx = StyleEffect(.bevel, b.highlightColor, b.highlightMode, b.highlightOpacity)
            fx.shade = b.shadowColor.simd
            fx.shadeOpacity = clamp(b.shadowOpacity, 0, 1)
            fx.shadeMode = b.shadowMode.shaderIndex
            fx.light = Self.direction(b.useGlobalLight ? light.angle : b.angle)
            let altitude = Self.bounded(b.useGlobalLight ? light.altitude : b.altitude, 0...90) * (.pi / 180)
            let depth = Self.bounded(b.depth, 0...10) * (b.direction == .up ? 1 : -1)
            fx.geometry = SIMD4(Self.pixels(b.size), Self.pixels(b.soften), altitude, depth)
            fx.technique = Self.index(b.technique, in: BevelTechnique.allCases)
            fx.position = Self.index(b.style, in: BevelStyle.allCases)
            if b.style == .strokeEmboss, let stroke = style.stroke {
                fx.offset = Self.strokeWidths(stroke)
                fx.geometry.x = max(fx.geometry.x, fx.offset.x + fx.offset.y)
            }
            add(fx, contour: b.glossContour, antialias: b.antiAliased)
        }
        if let s = style.stroke, s.isEnabled {
            var fx = StyleEffect(.stroke, s.color, s.blendMode, s.opacity)
            fx.offset = Self.strokeWidths(s)
            fx.geometry.x = Self.pixels(s.size)
            fx.gradientStyle = Self.index(s.gradientStyle, in: GradientStyle.allCases)
            let direction = Self.direction(s.gradientAngle)
            // The stroke frame encloses whole pixels and retains a one-pixel
            // border even for an entirely inside stroke.
            let outset = style.usesCoverageDrawing == true ? max(1, ceil(fx.offset.y)) : 0
            fx.gradient = SIMD4(direction.x, direction.y, 1, outset)
            fx.flags = 32
            add(fx, gradient: s.gradient)
        }
    }

    func alignedEffects(canvas: IntRect, layer: IntRect) -> [StyleEffect] {
        var result = effects
        for (i, effect) in effects.enumerated() where effect.gradientIndex >= 0 {
            let linear = effect.flags & StyleEffect.pixelLine != 0
            guard linear || (effect.usesCoverage && effect.gradientStyle != 0) else { continue }
            let frame = effect.flags & 32 != 0 ? layer : canvas
            let size = SIMD2(Float(frame.width), Float(frame.height)) + 2 * effect.gradient.w
            let direction = SIMD2(effect.gradient.x, effect.gradient.y)
            let geometry = GradientFill.pixelGeometry(size: size, direction: direction, scale: effect.gradient.z, linear: linear)
            result[i].gradient = SIMD4(lowHalf: geometry.axis, highHalf: linear ? geometry.center : SIMD2(1, effect.gradient.w))
        }
        return result
    }

    static func extent(_ style: LayerStyle) -> Int {
        // Distance and size each cap at 2048. The extra spread and rounding
        // follow maxExtent, while the padded tile stays below Metal's limit.
        Int(ceil(bounded(style.maxExtent, 0...6146)))
    }

    private mutating func add(_ effect: StyleEffect, contour: EffectContour = .linear,
                              antialias: Bool = false, noise: Double = 0, gradient: Gradient? = nil) {
        var effect = effect
        if style.usesCoverageDrawing == true {
            effect.flags |= 1024
            switch effect.effect {
            case .stroke, .gradientOverlay, .dropShadow, .innerShadow, .outerGlow, .innerGlow:
                effect.flags |= 256
                if effect.gradientStyle == Self.index(GradientStyle.angle, in: GradientStyle.allCases) { effect.flags |= 128 }
            default: break
            }
        }
        let scale = Float(factor)
        if effect.usesCoverage, effect.geometry.x > 0, effect.effect == .dropShadow || effect.effect == .innerShadow {
            effect.offset = effect.offset.rounded(.toNearestOrAwayFromZero)
        }
        effect.offset /= scale
        effect.geometry.x /= scale
        if effect.effect == .bevel { effect.geometry.y /= scale }
        effect.contour = Self.index(contour, in: EffectContour.allCases)
        if antialias { effect.flags |= 1 }
        effect.noise = Self.fraction(noise)
        if let gradient {
            effect.gradientIndex = Int32(gradients.count)
            gradients.append(contentsOf: gradient.lut().map(\.simd))
        }
        if effect.effect != .colorOverlay && effect.effect != .gradientOverlay && effect.effect != .patternOverlay {
            effect.slice = Int32(sliceCount)
            sliceCount += 1
        }
        effects.append(effect)
    }

    private static func index<T: Equatable>(_ value: T, in values: [T]) -> Int32 {
        Int32(values.firstIndex(of: value) ?? 0)
    }

    private static func direction(_ degrees: Double) -> SIMD2<Float> {
        let radians = (degrees.isFinite ? degrees.truncatingRemainder(dividingBy: 360) : 0) * (.pi / 180)
        return SIMD2(Float(cos(radians)), Float(-sin(radians)))
    }

    private static func strokeWidths(_ stroke: StrokeEffect) -> SIMD2<Float> {
        let size = pixels(stroke.size)
        switch stroke.position {
        case .inside: return SIMD2(size, 0)
        case .center: return SIMD2(repeating: size * 0.5)
        case .outside: return SIMD2(0, size)
        }
    }

    private static func pixels(_ value: Double) -> Float { bounded(value, 0...2048) }
    private static func fraction(_ value: Double) -> Float { bounded(value, 0...1) }
    private static func bounded(_ value: Double, _ range: ClosedRange<Double>) -> Float {
        Float(value.isFinite ? clamp(value, range.lowerBound, range.upperBound) : range.lowerBound)
    }

    /// Curve samples in coverage space. Compact control points define the named shapes.
    static let contours: [Float] = EffectContour.allCases.flatMap { curve in
        (0..<256).map { index in
            let x = Float(index) / 255
            switch curve {
            case .linear: return x
            case .cone: return 1 - abs(2 * x - 1)
            case .coneInverted: return abs(2 * x - 1)
            case .cove: return 1 - cos(x * .pi / 2)
            case .gaussian: return exp(-12 * (x - 1) * (x - 1))
            case .halfRound: return sqrt(max(0, 1 - (1 - x) * (1 - x)))
            case .ring: return 0.5 - 0.5 * cos(2 * .pi * x)
            case .rollingSlope: return x - 0.12 * sin(3 * .pi * x) * sin(.pi * x)
            case .sawtooth: return x == 1 ? 1 : (x * 3).truncatingRemainder(dividingBy: 1)
            }
        }
    }
}
