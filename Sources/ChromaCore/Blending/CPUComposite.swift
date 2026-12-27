/// A prepared, point-sampled RGB composite for CPU consumers. Pattern Overlay is sampled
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

    /// Where the composite can have coverage. Everything outside is transparent. Clipped layers and adjustments add none.
    package func coveredBounds(in canvas: IntRect) -> IntRect { Self.coveredBounds(stack, in: canvas) }

    private static func coveredBounds(_ stack: [Chain], in area: IntRect) -> IntRect {
        stack.reduce(nil as IntRect?) { result, chain in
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
        /// Set inside a Pass Through group with Fill below 100%.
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
            let sampler: PatternFillSampler
            let mode: BlendMode
            let opacity: Float
            let fill: Float
            let seed: UInt32

            /// The layer's appearance on its own.
            func paint(_ raw: SIMD4<Float>, at point: IntPoint) -> SIMD4<Float> {
                guard raw.w > 0 else { return .zero }
                return paint(over: SIMD4((SIMD3(raw.x, raw.y, raw.z) / raw.w) * fill, fill), at: point) * raw.w
            }

            func paint(over color: SIMD4<Float>, at point: IntPoint) -> SIMD4<Float> {
                let noise = mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: seed) : 0
                return BlendMath.composite(src: sampler.pixel(at: point) * opacity, dst: color, mode: mode, opacity: 1, dissolveNoise: noise)
            }
        }

        let content: Content
        let overlay: Overlay?
        /// `Layer.drawsEffectsOnComposite`.
        let finishes: Bool
        let opacity: Float
        let knockout: LayerKnockout
        let showsOnlyItself: Bool
        let isMeasuredClipped: Bool
        /// Whether the content of a group is composited with the backdrop. Its knockouts then reach as far as the group's own.
        let passesThrough: Bool
        /// Set on such a group with Fill below 100%, which keeps its own pixels and lets in part of the backdrop.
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
            guard layer.isVisible, layer.opacity > 0 else { return nil }
            isMeasuredClipped = layer.isMeasuredClipped
            let ignoresKnockout = ignoresKnockout || isMeasuredClipped
            if layer.kind != .adjustment, layer.style?.drawsPattern == true, let effect = layer.style?.patternOverlay {
                overlay = Overlay(sampler: effect.fill.sampler(), mode: effect.blendMode, opacity: effect.opacity,
                                  fill: clamp(layer.fillOpacity, 0, 1),
                                  seed: effect.blendMode == .dissolve ? effect.dissolveSeed(for: layer.id) : 0)
            } else {
                overlay = nil
            }
            knockout = ignoresKnockout ? .none : layer.activeKnockout
            showsOnlyItself = layer.showsOnlyItself
            guard overlay != nil || layer.fillOpacity > 0 || knockout != .none || showsOnlyItself else { return nil }
            finishes = layer.drawsEffectsOnComposite
            // Other effects take the content after Fill has faded it.
            let hasEffects = !finishes && layer.kind != .adjustment && layer.style?.drawsEffects == true
            let separatesFill = !hasEffects && (finishes || layer.blendMode.fillNeutral != nil || knockout != .none)
            fill = separatesFill ? clamp(layer.fillOpacity, 0, 1) : 1
            let opacity = clamp(overlay == nil && !separatesFill ? layer.opacity * layer.fillOpacity : layer.opacity, 0, 1)
            guard opacity > 0 || showsOnlyItself else { return nil }
            passesThrough = layer.passesThrough(hasClips: hasClips, ignoringKnockout: ignoresKnockout)
            groupFill = passesThrough && layer.fillOpacity < 1 ? layer.fillOpacity : nil
            switch layer.content {
            case .pixels(let raster), .text(_, let raster), .shape(_, let raster):
                guard let bounds = raster.surface.allocatedBounds else { return nil }
                content = .raster(raster, bounds.offset(by: raster.offset))
            case .solidColor(let color): content = .solid(color.premultiplied)
            case .gradientFill(let fill): content = .gradient(fill.sampler(in: bounds, for: layer), bounds)
            case .patternFill(let fill):
                guard fill.isValid else { return nil }
                content = .pattern(fill.sampler(), bounds)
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
            coverage = LayerCoverage(layer)
            wordMask = range == .unbounded || depth == .sixteen
            mode = layer.blendMode
            seed = mode == .dissolve ? BlendMath.dissolveSeed(layer.id) : 0
        }

        func raw(at point: IntPoint) -> SIMD4<Float> {
            switch content {
            case .raster(let raster, let bounds): bounds.contains(point) ? raster.pixel(atDocument: point) : .zero
            case .solid(let color): color
            case .gradient(let fill, let bounds): bounds.contains(point) ? fill.color(at: point).premultiplied : .zero
            case .pattern(let fill, let bounds): bounds.contains(point) ? fill.pixel(at: point) : .zero
            case .group(let children): CPUComposite.composite(children, at: point, over: .zero)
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
            if finishes { return finish(source, over: backdrop, below: below, at: point) }
            let noise = mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: seed) : 0
            let source = overlay?.paint(source, at: point) ?? source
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

        /// The content on the backdrop with its Fill, then the overlay on that, then both mixed in by coverage and opacity.
        private func finish(_ source: SIMD4<Float>, over backdrop: SIMD4<Float>, below: Below, at point: IntPoint) -> SIMD4<Float> {
            let coverage = source.w * weight(at: point)
            guard coverage > 0 else { return backdrop }
            var color = BlendMath.opaque(SIMD3(source.x, source.y, source.z) / source.w, over: backdrop, in: below.passing,
                                         mode: mode, fill: fill, coverage: coverage)
            color = overlay?.paint(over: color, at: point) ?? color
            return backdrop * (1 - coverage) + color * coverage
        }

        func composite(at point: IntPoint, over backdrop: SIMD4<Float>, below: Below) -> SIMD4<Float> {
            var (backdrop, below) = (backdrop, below)
            if isMeasuredClipped {
                backdrop = backdrop.w > 0 ? SIMD4(SIMD3(backdrop.x, backdrop.y, backdrop.z) / backdrop.w, 1) : SIMD4(0, 0, 0, 1)
                below = Below()
            }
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
            case .group(let children) where groupFill != nil:
                let own = CPUComposite.composite(children, at: point, over: .zero,
                                                 below: Below(passing: .init(color: backdrop, fill: groupFill ?? 1)))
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
            if chain.clips.isEmpty {
                result = chain.base.composite(at: point, over: result, below: below)
                continue
            }
            let base = chain.base.raw(at: point)
            guard base.w > 0 else { continue }
            var colors = SIMD4(SIMD3(base.x, base.y, base.z) / base.w, 1)
            for clip in chain.clips { colors = clip.composite(at: point, over: colors, below: Below()) }
            result = chain.base.blend(colors * base.w, over: result, below: below, at: point)
        }
        return result
    }
}
