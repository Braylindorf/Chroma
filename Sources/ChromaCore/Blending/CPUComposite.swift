/// A prepared, point-sampled RGB composite for CPU consumers. Pattern Overlay is sampled
/// directly. Effects needing neighborhood geometry and native inks have dedicated renderers.
package struct CPUComposite: Sendable {
    private let stack: [Chain]
    private let mode: ColorMode

    package init(_ document: Document) {
        stack = Self.prepare(document.layers, bounds: document.bounds, profile: document.colorProfile,
                             range: .init(pixelFormat: document.pixelFormat), depth: document.bitDepth)
        mode = document.colorMode
    }

    package func pixel(at point: IntPoint) -> SIMD4<Float> {
        let color = Self.composite(stack, at: point, over: .zero)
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

            func paint(_ raw: SIMD4<Float>, at point: IntPoint) -> SIMD4<Float> {
                guard raw.w > 0 else { return .zero }
                let base = SIMD4((SIMD3(raw.x, raw.y, raw.z) / raw.w) * fill, fill)
                let noise = mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: seed) : 0
                return BlendMath.composite(src: sampler.pixel(at: point) * opacity,
                                           dst: base, mode: mode, opacity: 1, dissolveNoise: noise) * raw.w
            }
        }

        let content: Content
        let overlay: Overlay?
        let opacity: Float
        let showsOnlyItself: Bool
        /// Set on a Pass Through group whose content is composited apart from the backdrop.
        let groupFill: Float?
        /// Below 1 only in a blend mode that scales the source color with Fill. `opacity` includes Fill in the others.
        let fill: Float
        let coverage: LayerCoverage
        let wordMask: Bool
        let mode: BlendMode
        let seed: UInt32
        let range: AdjustmentMath.Range

        init?(_ layer: Layer, bounds: IntRect, profile: WorkingColorProfile, range: AdjustmentMath.Range, depth: BitDepth) {
            guard layer.isVisible, layer.opacity > 0 else { return nil }
            if layer.kind != .adjustment, layer.style?.drawsPattern == true, let effect = layer.style?.patternOverlay {
                overlay = Overlay(sampler: effect.fill.sampler(), mode: effect.blendMode, opacity: effect.opacity,
                                  fill: clamp(layer.fillOpacity, 0, 1),
                                  seed: effect.blendMode == .dissolve ? effect.dissolveSeed(for: layer.id) : 0)
            } else {
                overlay = nil
            }
            showsOnlyItself = layer.showsOnlyItself
            guard overlay != nil || layer.fillOpacity > 0 || showsOnlyItself else { return nil }
            // Effects take the content after Fill has faded it.
            let hasEffects = layer.kind != .adjustment && layer.style?.drawsEffects == true
            let scalesColor = !hasEffects && layer.blendMode.fillNeutral != nil
            fill = scalesColor ? clamp(layer.fillOpacity, 0, 1) : 1
            let opacity = clamp(overlay == nil && !scalesColor ? layer.opacity * layer.fillOpacity : layer.opacity, 0, 1)
            guard opacity > 0 || showsOnlyItself else { return nil }
            groupFill = overlay == nil && layer.isGroup && layer.artboard == nil && layer.blendMode == .passThrough
                && layer.fillOpacity < 1 ? layer.fillOpacity : nil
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
                let children = CPUComposite.prepare(group.children, bounds: bounds, profile: profile, range: range, depth: depth)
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

        func blend(_ source: SIMD4<Float>, over backdrop: SIMD4<Float>, through group: BlendMath.GroupBackdrop?,
                   at point: IntPoint) -> SIMD4<Float> {
            let noise = mode == .dissolve ? BlendMath.dissolveNoise(at: point, seed: seed) : 0
            let source = overlay?.paint(source, at: point) ?? source
            if let group {
                return BlendMath.composite(src: source, dst: backdrop, over: group, mode: mode, opacity: weight(at: point),
                                           fill: fill, dissolveNoise: noise)
            }
            return BlendMath.composite(src: source, dst: backdrop, mode: mode, opacity: weight(at: point),
                                       fill: fill, dissolveNoise: noise)
        }

        func composite(at point: IntPoint, over backdrop: SIMD4<Float>,
                       through group: BlendMath.GroupBackdrop? = nil) -> SIMD4<Float> {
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
                                                 through: .init(color: backdrop, fill: groupFill ?? 1))
                if showsOnlyItself { return own }
                return BlendMath.composite(src: own, dst: backdrop, mode: .normal, opacity: weight(at: point))
            case .group(let children) where mode == .passThrough && overlay == nil:
                let combined = CPUComposite.composite(children, at: point, over: backdrop, through: group)
                return backdrop + (combined - backdrop) * weight(at: point)
            default:
                return blend(raw(at: point), over: backdrop, through: group, at: point)
            }
        }
    }

    private static func prepare(_ layers: [Layer], bounds: IntRect, profile: WorkingColorProfile,
                                range: AdjustmentMath.Range, depth: BitDepth) -> [Chain] {
        var chains: [Chain] = []
        var index = 0
        while index < layers.count {
            let base = layers[index]
            index += 1
            let firstClip = index
            while index < layers.count && layers[index].isClippingMask { index += 1 }
            guard let node = Node(base, bounds: bounds, profile: profile, range: range, depth: depth) else { continue }
            let clips = base.kind == .adjustment ? [] : layers[firstClip..<index].compactMap { Node($0, bounds: bounds, profile: profile, range: range, depth: depth) }
            chains.append(Chain(base: node, clips: clips))
        }
        return chains
    }

    private static func composite(_ stack: [Chain], at point: IntPoint, over backdrop: SIMD4<Float>,
                                  through group: BlendMath.GroupBackdrop? = nil) -> SIMD4<Float> {
        var result = backdrop
        for chain in stack {
            if chain.clips.isEmpty {
                result = chain.base.composite(at: point, over: result, through: group)
                continue
            }
            let base = chain.base.raw(at: point)
            guard base.w > 0 else { continue }
            var colors = SIMD4(SIMD3(base.x, base.y, base.z) / base.w, 1)
            for clip in chain.clips { colors = clip.composite(at: point, over: colors) }
            result = chain.base.blend(colors * base.w, over: result, through: group, at: point)
        }
        return result
    }
}
