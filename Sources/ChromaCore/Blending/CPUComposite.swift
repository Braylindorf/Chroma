/// A prepared, point-sampled RGB composite for CPU consumers. Pattern and Gradient Overlay are sampled
/// directly. Effects needing neighborhood geometry and native inks have dedicated renderers.
package struct CPUComposite: Sendable {
    private let stack: [Chain]
    private let mode: ColorMode
    /// The Background layer, when a knockout reaches it.
    private let background: Node?

    package init(_ document: Document) {
        stack = Self.prepare(document.layers, bounds: document.bounds, profile: document.colorProfile,
                             range: .init(pixelFormat: document.pixelFormat), depth: document.bitDepth)
        mode = document.colorMode
        background = document.layers.first?.isBackgroundLayer == true && Layer.revealsBackground(document.layers)
            ? Node(document.layers[0], bounds: document.bounds, profile: document.colorProfile,
                   range: .init(pixelFormat: document.pixelFormat), depth: document.bitDepth) : nil
    }

    package func pixel(at point: IntPoint) -> SIMD4<Float> {
        var below = Below()
        if let background {
            below.group = background.composite(at: point, over: .zero, below: .init())
            below.background = below.group
        }
        let color = Self.composite(stack, at: point, over: .zero, below: below)
        guard mode == .grayscale || mode == .bitmap else { return color }
        var luma = color.x * 0.299 + color.y * 0.587 + color.z * 0.114
        if mode == .bitmap { luma = luma >= 0.5 * color.w ? color.w : 0 }
        return SIMD4(luma, luma, luma, color.w)
    }

    /// Where the composite can have coverage. Everything outside is transparent.
    package func coveredBounds(in canvas: IntRect) -> IntRect { Self.coveredBounds(stack, in: canvas) }

    private static func coveredBounds(_ stack: [Chain], in area: IntRect) -> IntRect {
        stack.reduce(nil as IntRect?) { result, chain in
            if chain.base.maskDefinesShape { return area }
            let covered: IntRect = switch chain.base.content {
            case .raster(_, let bounds): bounds.intersection(area)
            case .solid, .gradient, .pattern: area
            case .adjustment: .zero
            case .group(let children): coveredBounds(children, in: area)
            case .artboard(let board, _): board.rect.intersection(area)
            }
            return covered.isEmpty ? result : result.union(covered)
        } ?? .zero
    }

    /// What a layer can reach below the composite it is drawn on.
    private struct Below {
        /// The composite under the nearest group, for a shallow knockout, and the Background for a deep one.
        var group = SIMD4<Float>.zero
        var background = SIMD4<Float>.zero
        /// Set when a Pass Through group needs coverage of its own.
        var passing: BlendMath.GroupBackdrop?
    }

    private struct Chain: Sendable {
        let base: Node
        let clips: [Node]
    }

    private struct Node: Sendable {
        enum Content: Sendable {
            case raster(RasterContent, IntRect)
            case solid(SIMD4<Float>)
            case gradient(GradientFillSampler, IntRect)
            case pattern(PatternFillSampler, IntRect)
            case adjustment(AdjustmentMath.Transform, identity: Bool)
            case group([Chain])
            case artboard(Artboard, [Chain])
        }

        struct Overlay: Sendable {
            struct Paint: Sendable {
                enum Source: Sendable {
                    case pattern(PatternFillSampler)
                    case gradient(GradientFillSampler)
                }
                let source: Source
                let mode: BlendMode
                let opacity: Float
                let seed: UInt32

                func color(at point: IntPoint) -> SIMD4<Float> {
                    switch source {
                    case .pattern(let sampler): sampler.pixel(at: point)
                    case .gradient(let sampler): sampler.color(at: point).premultiplied
                    }
                }
            }

            let paints: [Paint]
            let fill: Float
            let scalesOpacity: Bool

            init?(_ layer: Layer, in canvas: IntRect) {
                guard layer.kind != .adjustment, let style = layer.style, style.isEnabled else { return nil }
                var paints: [Paint] = []
                if style.drawsPattern, let effect = style.patternOverlay {
                    paints.append(Paint(source: .pattern(effect.fill.sampler()), mode: effect.blendMode, opacity: effect.opacity,
                                        seed: effect.dissolveSeed(for: layer.id)))
                }
                if let effect = style.gradientOverlay, effect.isEnabled {
                    var gradient = GradientFill(gradient: effect.gradient, style: effect.style, angle: effect.angle,
                                                scale: max(0.01, effect.scale), reverse: effect.reverse, dither: effect.dither)
                    gradient.usesCoverageDrawing = style.usesCoverageDrawing
                    gradient.usesPixelLine = effect.usesPixelLine
                    gradient.reflectedAngle = effect.style == .angle && style.usesCoverageDrawing == true
                    let frame = effect.alignWithLayer ? Self.frame(of: layer, in: canvas) : canvas
                    let sampler = GradientFillSampler(fill: gradient, bounds: frame, layer: layer.id)
                    paints.append(Paint(source: .gradient(sampler), mode: effect.blendMode, opacity: effect.opacity,
                                        seed: gradient.ditherSeed(for: layer.id)))
                }
                guard !paints.isEmpty else { return nil }
                self.paints = paints
                fill = clamp(layer.fillOpacity, 0, 1)
                scalesOpacity = style.usesCoverageDrawing == true
            }

            /// Like the style renderer, align to the placed content and the masks that shape the effect.
            private static func frame(of layer: Layer, in canvas: IntRect) -> IntRect {
                var bounds: IntRect
                if !layer.transparencyShapesLayer {
                    bounds = canvas
                } else if let shape = layer.activeEffectShapeMask {
                    bounds = shape.effectiveOutside == 0 ? shape.effectiveBounds : canvas
                } else if layer.masksShapeEffects {
                    bounds = canvas
                } else {
                    bounds = layer.raster?.contentBounds() ?? canvas
                }
                if !layer.layerMaskHidesEffects, let mask = layer.mask, mask.isEnabled, mask.effectiveOutside == 0 {
                    bounds = bounds.intersection(mask.effectiveBounds)
                }
                if !layer.vectorMaskHidesEffects, let mask = layer.vectorMask, mask.affectsCoverage, mask.effectiveOutside == 0 {
                    bounds = bounds.intersection(mask.effectiveBounds)
                }
                return bounds.isEmpty ? canvas : bounds
            }

            /// The layer's appearance on its own.
            func paint(_ raw: SIMD4<Float>, at point: IntPoint) -> SIMD4<Float> {
                guard raw.w > 0 else { return .zero }
                return paint(over: SIMD4((SIMD3(raw.x, raw.y, raw.z) / raw.w) * fill, fill), at: point) * raw.w
            }

            func paint(over color: SIMD4<Float>, at point: IntPoint) -> SIMD4<Float> {
                paints.reduce(color) { below, paint in
                    let noise = paint.mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: paint.seed) : 0
                    let source = paint.color(at: point) * paint.opacity
                    if scalesOpacity, paint.mode.scalesEffectOpacity {
                        return BlendMath.compositeEffect(src: source, dst: below, mode: paint.mode, dissolveNoise: noise)
                    }
                    return BlendMath.composite(src: source, dst: below, mode: paint.mode, dissolveNoise: noise)
                }
            }
        }

        let content: Content
        let overlay: Overlay?
        /// `Layer.drawsEffectsOnComposite`.
        let finishes: Bool
        /// Whether clipped layers blend with this one on its backdrop, `Layer.separatesClippedLayers`.
        let separatesClips: Bool
        /// The masks shape the stack, leaving source alpha to weight only the content.
        let maskDefinesShape: Bool
        /// Whether paint alpha scales Fill inside fill-neutral blend modes (only when Transparency Shapes Layer is off).
        let paintAlphaScalesFill: Bool
        /// For a plain blend, weighting Fill instead of coverage matters only in modes that scale color.
        let alphaScalesFill: Bool
        /// Cached vector shape coverage baked into the source pixels that must be unclipped before blending.
        let effectShape: LayerCoverage?
        /// Whether the overlay is part of the content when it meets the backdrop.
        let groupsOverlay: Bool
        let measuredStack: MeasuredStack?
        let opacity: Float
        let knockout: LayerKnockout
        let showsOnlyItself: Bool
        let isMeasuredClipped: Bool
        /// Whether the content of a group is composited with the backdrop. Its knockouts then reach as far as the group's own.
        let passesThrough: Bool
        /// A clipping base or reduced Fill keeps its own pixels while blending with the backdrop.
        let groupFill: Float?
        /// Below 1 only with a knockout or in a blend mode that scales the source color. `opacity` includes Fill otherwise.
        let fill: Float
        let coverage: LayerCoverage
        let wordMask: Bool
        let mode: BlendMode
        let seed: UInt32
        let range: AdjustmentMath.Range

        /// Clipped layers ignore their knockout, and so do the layers in a clipped Pass Through group.
        /// `hasClips` says that a visible layer is clipped to this one, whether or not it has a node.
        init?(_ layer: Layer, ignoresKnockout: Bool = false, hasClips: Bool = false, bounds: IntRect, profile: WorkingColorProfile, range: AdjustmentMath.Range,
              depth: BitDepth) {
            measuredStack = layer.measuredStack
            let isMeasured = measuredStack != nil
            // A measured base still needs its own coverage when no clips are left on it.
            let hasClips = hasClips || isMeasured
            guard layer.isVisible, layer.opacity > 0 || isMeasured else { return nil }
            isMeasuredClipped = layer.isMeasuredClipped
            let ignoresKnockout = ignoresKnockout || isMeasuredClipped
            overlay = Overlay(layer, in: bounds)
            knockout = ignoresKnockout ? .none : layer.activeKnockout
            showsOnlyItself = layer.showsOnlyItself
            separatesClips = isMeasured || (hasClips && layer.separatesClippedLayers)
            groupsOverlay = layer.groupsInteriorEffects
            guard overlay != nil || layer.fillOpacity > 0 || knockout != .none || showsOnlyItself || separatesClips else { return nil }
            finishes = layer.drawsEffectsOnComposite(hasClips: separatesClips)
            alphaScalesFill = !layer.transparencyShapesLayer && layer.blendMode.fillNeutral != nil && knockout == .none
            paintAlphaScalesFill = !layer.transparencyShapesLayer
            maskDefinesShape = (!layer.transparencyShapesLayer && (finishes || (separatesClips && layer.separatesClippedLayers)))
                || (finishes && layer.masksShapeEffects)
            let activeEffectShape = finishes ? layer.activeEffectShapeMask : nil
            effectShape = activeEffectShape.map { LayerCoverage(pixel: nil, vector: $0) }
            // Other effects take the content after Fill has faded it.
            let hasEffects = !finishes && layer.kind != .adjustment && layer.style?.drawsEffects == true
            let separatesFill = !hasEffects && (finishes || separatesClips || layer.blendMode.fillNeutral != nil || knockout != .none)
            fill = separatesFill && (!isMeasured || layer.separatesClippedLayers) ? clamp(layer.fillOpacity, 0, 1) : 1
            let opacity = clamp(overlay == nil && !separatesFill ? layer.opacity * layer.fillOpacity : layer.opacity, 0, 1)
            guard opacity > 0 || showsOnlyItself || isMeasured else { return nil }
            passesThrough = layer.passesThrough(ignoringKnockout: ignoresKnockout)
            groupFill = passesThrough && (hasClips || showsOnlyItself || layer.fillOpacity < 1) ? layer.fillOpacity : nil
            switch layer.content {
            // A measured base without pixels still leaves nothing of what is below it.
            case .pixels(let raster), .text(_, let raster), .shape(_, let raster):
                if let bounds = raster.surface.allocatedBounds { content = .raster(raster, bounds.offset(by: raster.offset)) }
                else if isMeasured || maskDefinesShape { content = .solid(.zero) } else { return nil }
            case .solidColor(let color): content = .solid(color.premultiplied)
            case .gradientFill(let fill): content = .gradient(fill.sampler(in: bounds, for: layer), bounds)
            case .patternFill(let fill):
                if fill.isValid { content = .pattern(fill.sampler(), bounds) } else if isMeasured { content = .solid(.zero) } else { return nil }
            case .adjustment(let adjustment):
                let resolved = adjustment.resolved(for: profile)
                content = .adjustment(AdjustmentMath.prepare(resolved, range: range),
                                      identity: range == .unbounded && AdjustmentMath.isUnboundedIdentity(resolved))
            case .group(let group):
                let children = CPUComposite.prepare(
                    group.children, ignoresKnockout: ignoresKnockout && passesThrough, bounds: bounds, profile: profile,
                    range: range, depth: depth)
                if let artboard = group.artboard { content = .artboard(artboard, children) }
                else { content = .group(children) }
            case .inks: return nil
            }
            self.opacity = opacity
            self.range = range
            coverage = LayerCoverage(pixel: layer.mask.flatMap { $0.isEnabled ? $0 : nil },
                                     vector: (layer.vectorMask ?? activeEffectShape).flatMap { $0.affectsCoverage ? $0 : nil })
            wordMask = range == .unbounded || depth == .sixteen
            mode = layer.blendMode
            seed = mode == .dissolve ? BlendMath.dissolveSeed(layer.id) : 0
        }

        func raw(at point: IntPoint, over backdrop: SIMD4<Float> = .zero) -> SIMD4<Float> {
            switch content {
            case .raster(let raster, let bounds): bounds.contains(point) ? raster.pixel(atDocument: point) : .zero
            case .solid(let color): color
            case .gradient(let fill, let bounds): bounds.contains(point) ? fill.color(at: point).premultiplied : .zero
            case .pattern(let fill, let bounds): bounds.contains(point) ? fill.pixel(at: point) : .zero
            case .group(let children):
                CPUComposite.composite(children, at: point, over: .zero,
                                       below: Below(passing: groupFill.map { .init(color: backdrop, fill: $0) }))
            case .artboard(let board, let children):
                board.rect.contains(point)
                    ? CPUComposite.composite(children, at: point, over: board.background.color.premultiplied) : .zero
            case .adjustment: .zero
            }
        }

        func weight(at point: IntPoint) -> Float {
            if coverage.vector != nil || coverage.isAdjusted { return opacity * coverage.value(at: point, word: wordMask) }
            guard let mask = coverage.pixel else { return opacity }
            if mask.is16Bit { return opacity * mask.coverage(atDocument: point) }
            return opacity * Float(mask.value(atDocument: point)) / 255
        }

        func blend(_ source: SIMD4<Float>, over backdrop: SIMD4<Float>, below: Below,
                   at point: IntPoint) -> SIMD4<Float> {
            if finishes { return finish(source, clips: [], over: backdrop, below: below, at: point) }
            let noise = mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: seed) : 0
            var source = overlay?.paint(source, at: point) ?? source
            var fill = fill
            if alphaScalesFill, source.w > 0 {
                fill *= source.w
                source /= source.w
            }
            if knockout != .none {
                return BlendMath.knockOut(src: source, dst: backdrop, to: knockout == .deep ? below.background : below.group,
                                          mode: mode, opacity: weight(at: point), fill: fill, dissolveNoise: noise)
            }
            if let group = below.passing {
                return BlendMath.composite(src: source, dst: backdrop, over: group, mode: mode, opacity: weight(at: point),
                                           fill: fill, dissolveNoise: noise)
            }
            return BlendMath.composite(src: source, dst: backdrop, mode: mode, opacity: weight(at: point),
                                       fill: fill, dissolveNoise: noise)
        }

        /// The content on the backdrop with its Fill, then `clips` and the overlay on that, then all of it mixed in by coverage
        /// and opacity.
        func finish(_ source: SIMD4<Float>, clips: [Node], over backdrop: SIMD4<Float>, below: Below, at point: IntPoint) -> SIMD4<Float> {
            var coverage = (maskDefinesShape ? 1 : source.w) * weight(at: point)
            if mode == .dissolve { coverage = coverage >= 1 || BlendMath.dissolveNoise(at: point, seed: seed) < coverage ? 1 : 0 }
            guard coverage > 0 else { return backdrop }
            var color = colors(source, clips: clips, over: backdrop, below: below, coverage: coverage, at: point)
            if !groupsOverlay { color = overlay?.paint(over: color, at: point) ?? color }
            return backdrop * (1 - coverage) + color * coverage
        }

        /// The content on the backdrop with its Fill and `clips` on that, at full coverage.
        func colors(_ source: SIMD4<Float>, clips: [Node], over backdrop: SIMD4<Float>, below: Below, coverage: Float,
                    at point: IntPoint) -> SIMD4<Float> {
            var paint = source
            if let effectShape, paint.w > 0 {
                let shapeWeight = effectShape.value(at: point, word: wordMask)
                if shapeWeight > 0 && shapeWeight < 1 {
                    paint *= min(1 / shapeWeight, 1 / paint.w)
                }
            }
            var content = maskDefinesShape ? paint : SIMD4(SIMD3(paint.x, paint.y, paint.z) / paint.w, 1)
            if groupsOverlay { content = overlay?.paint(over: content, at: point) ?? content }
            let exposed = switch knockout {
            case .none: backdrop
            case .shallow: below.group
            case .deep: below.background
            }
            let rgb = SIMD3(content.x, content.y, content.z)
            let alpha: Float = maskDefinesShape ? content.w : 1
            let color: SIMD4<Float>
            if alpha <= 0 {
                color = exposed
            } else if !maskDefinesShape || paintAlphaScalesFill {
                color = BlendMath.opaque(rgb / alpha, over: exposed, in: knockout == .none ? below.passing : nil,
                                         mode: mode, fill: fill * alpha, coverage: coverage)
            } else {
                let blended = BlendMath.opaque(rgb / alpha, over: exposed, in: knockout == .none ? below.passing : nil,
                                               mode: mode, fill: fill, coverage: coverage * alpha)
                color = exposed + (blended - exposed) * alpha
            }
            return clips.reduce(color) { $1.composite(at: point, over: $0, below: Below()) }
        }

        func composite(at point: IntPoint, over backdrop: SIMD4<Float>, below: Below) -> SIMD4<Float> {
            var below = below
            if isMeasuredClipped { below = Below() }
            switch content {
            case .adjustment(let adjust, let identity):
                if identity && (mode == .normal || mode == .passThrough || mode == .dissolve) { return backdrop }
                let strength = weight(at: point)
                guard backdrop.w > 0, strength > 0 else { return backdrop }
                var color = SIMD3(backdrop.x, backdrop.y, backdrop.z) / backdrop.w
                if range == .unbounded { color = AdjustmentMath.fitFloat32(color) }
                let xy = SIMD2(UInt32(truncatingIfNeeded: point.x), UInt32(truncatingIfNeeded: point.y))
                var corrected = adjust(color, xy)
                if fill < 1, let neutral = mode.fillNeutral { corrected = BlendMath.scaleFill(corrected, fill, neutral: neutral) }
                let blended = BlendMath.blendColor(color, corrected, mode)
                let mix = mode == .dissolve ? (BlendMath.dissolveNoise(at: point, seed: seed) < strength ? 1 : 0) : strength
                let associated = SIMD4(blended * backdrop.w, backdrop.w)
                if range == .unbounded { return AdjustmentMath.mixAssociated(backdrop, associated, coverage: mix) }
                return backdrop + (associated - backdrop) * mix
            case .group where groupFill != nil:
                let own = raw(at: point, over: backdrop)
                if showsOnlyItself { return own }
                return BlendMath.composite(src: own, dst: backdrop, mode: .normal, opacity: weight(at: point))
            case .group(let children) where passesThrough:
                var inside = below
                inside.group = backdrop
                let combined = CPUComposite.composite(children, at: point, over: backdrop, below: inside)
                return backdrop + (combined - backdrop) * weight(at: point)
            default:
                return blend(raw(at: point), over: backdrop, below: below, at: point)
            }
        }
    }

    private static func prepare(_ layers: [Layer], ignoresKnockout: Bool = false, bounds: IntRect, profile: WorkingColorProfile,
                                range: AdjustmentMath.Range, depth: BitDepth) -> [Chain] {
        var chains: [Chain] = []
        var index = 0
        while index < layers.count {
            let base = layers[index]
            index += 1
            let firstClip = index
            while index < layers.count && layers[index].isClippingMask { index += 1 }
            let clipped = base.kind == .adjustment ? [] : layers[firstClip..<index]
            let clips = clipped.compactMap {
                Node($0, ignoresKnockout: true, bounds: bounds, profile: profile, range: range, depth: depth)
            }
            guard let node = Node(base, ignoresKnockout: ignoresKnockout, hasClips: clipped.contains(where: \.isVisible), bounds: bounds,
                                  profile: profile, range: range, depth: depth) else { continue }
            chains.append(Chain(base: node, clips: clips))
        }
        return chains
    }

    private static func composite(_ stack: [Chain], at point: IntPoint, over backdrop: SIMD4<Float>,
                                  below: Below = Below()) -> SIMD4<Float> {
        var result = backdrop
        for chain in stack {
            if chain.clips.isEmpty && !chain.base.separatesClips {
                result = chain.base.composite(at: point, over: result, below: below)
                continue
            }
            let base = chain.base.raw(at: point, over: result)
            if let measured = chain.base.measuredStack {
                guard base.w > 0 || chain.base.maskDefinesShape else { result = .zero; continue }
                let color = chain.base.colors(base, clips: chain.clips, over: result, below: below,
                                              coverage: (chain.base.maskDefinesShape ? 1 : base.w) * chain.base.weight(at: point), at: point)
                if chain.base.maskDefinesShape { result = color; continue }
                result = color.w <= 0 ? .zero : measured == .withCoverage ? color * (base.w / color.w) : color
                continue
            }
            if chain.base.separatesClips {
                result = chain.base.finish(base, clips: chain.clips, over: result, below: below, at: point)
                continue
            }
            guard base.w > 0 || chain.base.maskDefinesShape else { continue }
            var colors = base.w > 0 ? SIMD4(SIMD3(base.x, base.y, base.z) / base.w, 1) : .zero
            for clip in chain.clips { colors = clip.composite(at: point, over: colors, below: Below()) }
            result = chain.base.blend(colors * base.w, over: result, below: below, at: point)
        }
        return result
    }
}
