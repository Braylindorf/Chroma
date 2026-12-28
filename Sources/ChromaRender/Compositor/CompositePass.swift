import ChromaCore
import Foundation
import Metal

struct CompositePlane {
    let texture: any MTLTexture
    let origin: IntPoint
    var isConstant = false
    /// Raw tile samples use their storage association. Derived textures are premultiplied.
    var tileFormat: PixelFormat? = nil
    var residency: Metal4Residency.Lease? = nil
    /// Set when a Pass Through group needs coverage of its own.
    var group: (below: Reference, fill: Float)? = nil
    var knockouts = Knockouts.reach(group: nil, background: nil)

    /// Pixels a blend reads besides its target.
    struct Reference {
        let texture: any MTLTexture
        let origin: IntPoint
        let residency: Metal4Residency.Lease?
    }

    /// What layers drawn on this plane expose by knocking out. Nil is transparent, as at the bottom of an isolated group.
    enum Knockouts {
        case reach(group: Reference?, background: Reference?)
        /// The colors of a clipping stack.
        case ignored
    }

    var reference: Reference { Reference(texture: texture, origin: origin, residency: residency) }

    /// The plane as the children of a Pass Through group see it, with `below` the composite under the group.
    func inside(groupOver below: Reference) -> CompositePlane {
        guard case .reach(_, let background) = knockouts else { return self }
        var plane = self
        plane.knockouts = .reach(group: below, background: background)
        return plane
    }
}

/// Encodes dirty regions on one command. Temporary compositing textures are returned to
/// the pass as their sibling scopes complete and can serve subsequent regions on the command.
final class CompositePass {
    private let context: MetalContext
    private let command: FrameCommand
    private var cache: LayerTextureCache
    private let pipeline: any MTLComputePipelineState
    private let dummy: any MTLTexture
    private let adjustments: AdjustmentGPU
    private let styles: LayerStyleCache
    private let stylePass: LayerStylePass
    private lazy var floatStylePass = LayerStylePass(context: context, command: command, float32: true,
                                                    capture: capture)
    private let capture: ViewportFrameCapture?
    private let exactOutput: Bool
    private let float32Readback: Bool
    private let preciseReadback: Bool
    private var encoder: (FrameComputeEncoder)?
    private var scratchFormat: MTLPixelFormat = .rgba16Float
    private struct ScratchKey: Hashable {
        let size: IntSize
        let format: MTLPixelFormat
    }
    private var scratch: [ScratchKey: [any MTLTexture]] = [:]

    init(context: MetalContext, command: FrameCommand, cache: LayerTextureCache,
         styles: LayerStyleCache, exactOutput: Bool = false, float32Readback: Bool = false,
         capture: ViewportFrameCapture? = nil) throws {
        self.context = context
        self.command = command
        self.cache = cache
        self.styles = styles
        self.exactOutput = exactOutput
        self.float32Readback = float32Readback
        self.capture = capture
        preciseReadback = exactOutput || float32Readback
        stylePass = LayerStylePass(context: context, command: command, float32: preciseReadback, capture: capture)
        pipeline = try context.computePipeline("chroma_composite")
        dummy = try context.compositeDummy()
        adjustments = AdjustmentGPU(context: context)
    }

    func encode(_ plan: [RenderLayer], into output: CompositePlane, region: IntRect,
                backdrop: CompositePlane? = nil, background: RenderLayer? = nil, outputMode: ColorMode = .rgb,
                regionCache: LayerTextureCache? = nil) throws {
        if let regionCache { cache = regionCache }
        if output.texture.pixelFormat != scratchFormat {
            scratchFormat = output.texture.pixelFormat
            scratch.removeAll()
        }
        let chunk = 2048
        for y in stride(from: region.minY, to: region.maxY, by: chunk) {
            for x in stride(from: region.minX, to: region.maxX, by: chunk) {
                let rect = IntRect(x: x, y: y, width: min(chunk, region.maxX - x), height: min(chunk, region.maxY - y))
                try apply(.replace, from: backdrop, to: output, region: rect)
                if let background, background.isDrawn {
                    try withScratch(rect) { exposed in
                        try apply(.replace, to: exposed, region: rect)
                        try composite(background, into: exposed, region: rect)
                        var output = output
                        output.knockouts = .reach(group: exposed.reference, background: exposed.reference)
                        try composite(plan, into: output, region: rect)
                    }
                } else {
                    try composite(plan, into: output, region: rect)
                }
                if outputMode == .grayscale || outputMode == .bitmap {
                    try apply(outputMode == .bitmap ? .bitmap : .neutral, to: output, region: rect)
                }
            }
        }
    }

    func finish() {
        encoder?.endEncoding()
        encoder = nil
    }

    private func computeEncoder() throws -> FrameComputeEncoder {
        if let encoder { return encoder }
        guard let result = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        result.setComputePipelineState(pipeline)
        encoder = result
        return result
    }

    private func composite(_ list: [RenderLayer], into target: CompositePlane, region: IntRect) throws {
        var index = 0
        while index < list.count {
            let base = list[index]
            index += 1
            // The first sibling has no base below it, even if it retains a clipping flag.
            let firstClip = index
            while index < list.count && list[index].clipsToBase { index += 1 }
            guard base.isDrawn, !base.isOnlyExposed else { continue }

            if !base.includesLayer, case .reach = target.knockouts {
                // The layers of a group that a subset leaves out go straight onto the target. They still cut only as far as
                // the group lets them.
                let layer = base.layer, hasClips = list[firstClip..<index].contains(where: \.layer.isVisible)
                var target = target
                if layer.isClippingMask && firstClip > 1 {
                    target.knockouts = .ignored
                } else if !layer.passesThrough(hasClips: hasClips) || layer.fillOpacity < 1 {
                    target.knockouts = .reach(group: nil, background: nil)
                }
                try composite(base, into: target, region: region)
                continue
            }
            // An adjustment modifies its backdrop and has no standalone content alpha.
            if base.layer.measuredStack == nil && firstClip == index || !base.includesLayer || base.layer.kind == .adjustment {
                try composite(base, into: target, region: region)
            } else {
                let clips = list[firstClip..<index].filter(\.isDrawn)
                if clips.isEmpty && base.layer.measuredStack == nil {
                    try composite(base, into: target, region: region)
                } else {
                    try compositeClippingChain(base, clips: clips, into: target, region: region)
                }
            }
        }
    }

    private func composite(_ node: RenderLayer, into target: CompositePlane, region: IntRect,
                           targetIsRegionScratch: Bool = false) throws {
        let layer = node.layer
        if !node.includesLayer {
            if let board = layer.artboard {
                let clip = artboardRegion(board, in: region)
                guard !clip.isEmpty else { return }
                try withScratch(clip) { group in
                    try apply(.replace, to: group, region: clip)
                    try composite(node.children, into: group, region: clip)
                    try apply(.blend, from: group, to: target, region: clip)
                }
            } else {
                try compositeInPlace(node.children, into: target, region: region)
            }
            return
        }

        if let style = styles.parameters[layer.id], !style.effects.isEmpty {
            guard layer.opacity > 0 else { return }
            try compositeStyled(node, style: style, into: target, region: region)
            return
        }

        if layer.isMeasuredClipped, case .group(var group) = layer.content {
            group.isMeasuredClipped = false
            var node = node
            node.layer.content = .group(group)
            var colors = target
            (colors.knockouts, colors.group) = (.ignored, nil)
            return try composite(node, into: colors, region: region)
        }

        // The colors of a clipping stack keep a knockout from doing anything.
        let ignoresKnockout = if case .ignored = target.knockouts { true } else { false }
        let knocksOut = !ignoresKnockout && layer.activeKnockout != .none
        let opacity = layer.opacity * layer.fillOpacity
        if layer.showsOnlyItself {
            try drawOwnPixels(node, over: target, region: region) { try apply(.replace, from: $0, to: target, region: region) }
            return
        }
        guard opacity > 0 || (knocksOut && layer.opacity > 0) else { return }
        let mask = cache.masks[layer.id]
        switch layer.content {
        case .group(let group) where group.artboard != nil:
            guard let board = group.artboard else { return }
            let clip = artboardRegion(board, in: region)
            guard !clip.isEmpty else { return }
            try withScratch(clip) { scratch in
                try drawContent(node, into: scratch, region: clip)
                try apply(.blend, from: scratch, to: target, region: clip, layer: layer)
            }
        // Its clipped layers, if it had any, would have taken it to `compositeClippingChain`.
        case .group where layer.passesThrough(ignoringKnockout: ignoresKnockout):
            if opacity >= 1 && mask == nil {
                try compositeInPlace(node.children, into: target, region: region)
            } else if layer.fillOpacity < 1 {
                try drawOwnPixels(node, over: target, region: region) { pixels in
                    var appearance = layer
                    appearance.blendMode = .normal
                    try apply(.blend, from: pixels, to: target, region: region, layer: appearance)
                }
            } else {
                try withScratch(region) { scratch in
                    var backdrop = scratch
                    backdrop.group = target.group
                    backdrop.knockouts = target.knockouts
                    try apply(.replace, from: target, to: backdrop, region: region)
                    try composite(node.children, into: backdrop.inside(groupOver: target.reference), region: region)
                    try apply(.mix, from: backdrop, to: target, region: region, layer: layer)
                }
            }
        case .group:
            try withScratch(region) { group in
                try drawContent(node, into: group, region: region)
                try apply(.blend, from: group, to: target, region: region, layer: layer)
            }
        case .adjustment(let adjustment):
            // Exact readback already starts each chunk at texture coordinate (0, 0).
            if targetIsRegionScratch || (exactOutput && target.origin == region.origin) {
                try compositeAdjustment(adjustment, layer: layer, from: target, into: target,
                                        region: region, range: node.adjustmentRange)
            } else {
                try withScratch(region) { input in
                    try apply(.replace, from: target, to: input, region: region)
                    try compositeAdjustment(adjustment, layer: layer, from: input, into: target,
                                            region: region, range: node.adjustmentRange)
                }
            }
        default:
            try drawContent(node, into: target, region: region, styled: true)
        }
    }

    /// Collects the pixels of a Pass Through group with Fill below 100% apart from `target`, which they blend with in part.
    /// An adjustment in the group then can't change what is below.
    private func drawOwnPixels(_ node: RenderLayer, over target: CompositePlane, region: IntRect,
                               _ body: (CompositePlane) throws -> Void) throws {
        try withScratch(region) { scratch in
            try drawGroupPixels(node, into: scratch, over: target, region: region)
            try body(scratch)
        }
    }

    /// Keep the group's own coverage, but let its children's blend modes see the backdrop.
    private func drawGroupPixels(_ node: RenderLayer, into plane: CompositePlane, over target: CompositePlane, region: IntRect) throws {
        var group = plane
        group.group = (target.reference, node.layer.fillOpacity)
        if case .ignored = target.knockouts { group.knockouts = .ignored }
        try drawContent(node, into: group, region: region)
    }

    private func drawClippingBase(_ node: RenderLayer, into plane: CompositePlane, over target: CompositePlane, region: IntRect) throws {
        let ignoresKnockout = if case .ignored = target.knockouts { true } else { false }
        if node.layer.passesThrough(ignoringKnockout: ignoresKnockout) {
            try drawGroupPixels(node, into: plane, over: target, region: region)
        } else {
            try drawContent(node, into: plane, region: region)
        }
    }

    /// Draws the children of a Pass Through group straight onto the backdrop, keeping a copy of it if one of them exposes it.
    private func compositeInPlace(_ children: [RenderLayer], into target: CompositePlane, region: IntRect) throws {
        guard case .reach = target.knockouts, children.contains(where: { $0.isDrawn && $0.layer.activeKnockout == .shallow }) else {
            return try composite(children, into: target, region: region)
        }
        try withScratch(region) { below in
            try apply(.replace, from: target, to: below, region: region)
            try composite(children, into: target.inside(groupOver: below.reference), region: region)
        }
    }

    private func compositeAdjustment(_ adjustment: Adjustment, layer: Layer, from input: CompositePlane,
                                     into target: CompositePlane, region: IntRect, range: AdjustmentMath.Range) throws {
        try withScratch(region) { adjusted in
            // AdjustmentGPU owns its encoder and reads a texture local to this region.
            finish()
            try adjustments.encode(adjustment, input: input.texture, output: adjusted.texture,
                                   origin: region.origin, frameCommand: command, range: range)
            try apply(range == .unbounded ? .unboundedAdjustmentMix : .mix,
                      from: adjusted, to: target, region: region, layer: layer)
        }
    }

    /// Draws the base of a chain on the backdrop and the clips on that, all at full coverage, and hands over the colors with
    /// the base's style or, if it has no effects or `needsContent` is set, its content.
    private func drawStackColors(_ base: RenderLayer, clips: [RenderLayer], over target: CompositePlane, region: IntRect,
                                 needsContent: Bool = false,
                                 _ body: (_ colors: CompositePlane, _ content: CompositePlane, _ style: LayerStyleParameters?) throws -> Void) throws {
        let style = styles.parameters[base.layer.id].flatMap { $0.effects.isEmpty ? nil : $0 }
        try withScratch(region) { content in
            if style == nil || needsContent { try drawClippingBase(base, into: content, over: target, region: region) }
            try withScratch(region) { scratch in
                var colors = scratch
                colors.knockouts = .ignored
                var backdrop: CompositePlane? = target
                if base.layer.activeKnockout != .none, case .reach(let group, let background) = target.knockouts {
                    backdrop = (base.layer.activeKnockout == .deep ? background : group).map {
                        CompositePlane(texture: $0.texture, origin: $0.origin, residency: $0.residency)
                    }
                } else {
                    colors.group = target.group
                }
                try apply(.replace, from: backdrop, to: colors, region: region)
                if let style {
                    try compositeStyled(base, style: style, into: target, region: region, stage: .content, output: colors)
                } else if !base.layer.separatesClippedLayers {
                    // An adjustment measuring a grouped stack sees the colors before the base's Fill.
                    try apply(.opaque, from: content, to: colors, region: region)
                } else {
                    try apply(.content, from: content, to: colors, region: region, layer: base.layer)
                }
                colors.group = nil
                for clip in clips {
                    try composite(clip, into: colors, region: region, targetIsRegionScratch: true)
                }
                try body(colors, content, style)
            }
        }
    }

    private func compositeClippingChain(_ base: RenderLayer, clips: [RenderLayer],
                                        into target: CompositePlane, region: IntRect) throws {
        let style = styles.parameters[base.layer.id].flatMap { $0.effects.isEmpty ? nil : $0 }
        if let measured = base.layer.measuredStack {
            return try drawStackColors(base, clips: clips, over: target, region: region, needsContent: true) { colors, content, _ in
                if !base.layer.transparencyShapesLayer && base.layer.separatesClippedLayers {
                    try apply(.replace, from: colors, to: target, region: region)
                } else {
                    try apply(measured == .withCoverage ? .stack : .fullStack, from: colors, to: target, region: region, coverage: content)
                }
            }
        }
        if base.layer.separatesClippedLayers {
            guard base.layer.opacity > 0 else { return }
            try drawStackColors(base, clips: clips, over: target, region: region) { colors, content, style in
                if let style {
                    try compositeStyled(base, style: style, into: target, region: region, stage: .effects(over: colors))
                } else {
                    try apply(.cover, from: colors, to: target, region: region, layer: base.layer, coverage: content)
                }
            }
            return
        }
        let ignoresKnockout = if case .ignored = target.knockouts { true } else { false }
        guard base.layer.opacity > 0,
              style != nil || base.layer.fillOpacity > 0 || (!ignoresKnockout && base.layer.activeKnockout != .none) else { return }
        try withScratch(region) { coverage in
            try drawClippingBase(base, into: coverage, over: target, region: region)
            try withScratch(region) { scratch in
                var colors = scratch
                colors.knockouts = .ignored
                // Blend the clipped colors against the base's straight RGB, then apply its
                // coverage, opacity, mask and blend mode once to the combined clipping stack.
                try apply(.opaque, from: coverage, to: colors, region: region)
                for clip in clips {
                    try composite(clip, into: colors, region: region, targetIsRegionScratch: true)
                }
                if let style {
                    try compositeStyled(base, style: style, into: target, region: region, clippedColors: colors)
                } else {
                    try apply(.blend, from: colors, to: target, region: region, layer: base.layer, coverage: coverage)
                }
            }
        }
    }

    private func compositeStyled(_ node: RenderLayer, style: LayerStyleParameters, into target: CompositePlane,
                                 region: IntRect, clippedColors: CompositePlane? = nil, stage requested: LayerStylePass.Stage? = nil,
                                 output: CompositePlane? = nil) throws {
        let layer = node.layer
        let float32 = preciseReadback || layer.containsExact16BitRaster || layer.contains16BitLayerMask
        let pass = float32 && !preciseReadback ? floatStylePass : stylePass
        let format: MTLPixelFormat? = float32 ? .rgba32Float : nil
        var appearance = layer
        appearance.knockout = .none
        appearance.fillOpacity = 1 // The style shader has already applied fill to content.
        // Even a Normal layer needs the group's backdrop when an exterior effect blends with it.
        func blendsOutside() -> Bool {
            guard target.group != nil, layer.blendMode != .dissolve, style.style.usesCoverageDrawing == true else { return false }
            // With no exterior in this region, a glow or a knocked-out shadow cannot reach the group.
            if case .solidColor(let color) = layer.content, color.a == 1, layer.mask == nil, layer.vectorMask == nil,
               styles.canvas.contains(region), style.effects.allSatisfy({ $0.isBelowContent }),
               style.style.dropShadow?.layerKnocksOut != false { return false }
            return style.effects.contains { ($0.isBelowContent || $0.effect == .stroke || $0.effect == .bevel)
                && ($0.mode > BlendMode.dissolve.shaderIndex || $0.shadeMode > BlendMode.dissolve.shaderIndex) }
        }
        let stage = requested ?? (layer.drawsEffectsOnComposite() || blendsOutside() ? .finished : .appearance)
        let region = region.intersection(styles.domain)
        guard !region.isEmpty else { return }
        let paintingShape = styles.usesPaintRegion(for: layer.id, region: region)
        let cores: [IntRect]
        if paintingShape {
            cores = [region]
        } else {
            let tiles = styles.effectTiles
            cores = TiledSurface.tileCoords(covering: tiles.documentRect(region)).map {
                tiles.covering(TiledSurface.tileRect($0)).intersection(preciseReadback ? region : styles.domain)
            }
        }
        for core in cores {
            let pad = style.padding
            let sampled = core.insetBy(dx: -pad, dy: -pad)
            let key = LayerStyleCache.TileKey(layer: layer.id, rect: core)
            let dependencies = styles.dependencies(node, region: sampled)
            if !layer.masksShapeEffects {
                if node.hasTransformedRaster {
                    guard cache.transformedRasters[layer.id]?.bounds.intersects(sampled) == true else { continue }
                } else if layer.raster != nil, dependencies.first?.versions.isEmpty == true {
                    continue
                }
                if case .solidColor(let color) = layer.content, color.a <= 0 { continue }
            }

            let geometry: LayerStyleCache.Geometry
            if let cached = styles.lookup(key, dependencies: dependencies) {
                geometry = cached
            } else {
                let source = CompositePlane(texture: try pass.sourceTexture(core.size), origin: core.origin)
                var masks: (any MTLTexture)?
                var paint: CompositePlane?
                try withScratch(sampled, format: format) { raw in
                    try drawContent(node, into: raw, region: sampled, shapingEffects: true)
                    let effectShape = cache.effectShapeMask(for: layer.id)
                    if layer.masksShapeEffects {
                        // Keep the actual paint for blending. Only the canvas/shape outline and shaping masks define the effects.
                        let pixels = CompositePlane(texture: try pass.sourceTexture(core.size), origin: core.origin)
                        try apply(.replace, from: raw, to: pixels, region: core)
                        if let effectShape {
                            try apply(.unclipCoverage, to: pixels, region: core, mask: effectShape)
                        }
                        paint = pixels
                        let activeShape = node.transformedEffectShapeMask ?? layer.effectShapeMask
                        let shape = effectShape != nil && activeShape?.effectiveOutside == 0
                            ? sampled : sampled.intersection(styles.canvas)
                        if shape != sampled { try apply(.replace, to: raw, region: sampled) }
                        if !shape.isEmpty { try apply(.replace, to: raw, region: shape, color: SIMD4(repeating: 1)) }
                    }
                    if let mask = cache.mask(for: layer.id, shapesEffects: true),
                       mask.texture != nil || mask.defaultValue != 1 {
                        try apply(.multiplyCoverage, to: raw, region: sampled, mask: mask)
                    }
                    try apply(.replace, from: raw, to: source, region: core)
                    finish()
                    masks = try pass.masks(source: raw, region: core, style: style)
                }
                let residency = [command.registerDisplayResource(source.texture),
                                 masks.flatMap(command.registerDisplayResource),
                                 paint.flatMap { command.registerDisplayResource($0.texture) }].compactMap { $0 }
                geometry = LayerStyleCache.Geometry(source: source, masks: masks, paint: paint, residency: residency)
                styles.store(geometry, for: key, dependencies: dependencies)
            }

            let overlap = core.intersection(region)
            func draw(into styled: CompositePlane) throws {
                finish()
                try pass.composite(geometry, style: style, layer: layer, over: target, into: styled,
                                        region: overlap, bounds: styles.documentBounds,
                                        alignment: styles.alignments[layer.id] ?? styles.documentBounds, grid: cache.grid,
                                        clippedColors: clippedColors, cache: styles, stage: stage, mask: cache.masks[layer.id])
            }
            if let output {
                try draw(into: output)
                continue
            }
            try withScratch(overlap, format: format) { styled in
                try draw(into: styled)
                if stage.finishes { try apply(.replace, from: styled, to: target, region: overlap) }
                else { try apply(.blend, from: styled, to: target, region: overlap, layer: appearance) }
            }
        }
    }

    private func drawContent(_ node: RenderLayer, into target: CompositePlane, region: IntRect,
                             styled: Bool = false, shapingEffects: Bool = false) throws {
        let layer = node.layer
        switch layer.content {
        case .group(let group):
            if let board = group.artboard {
                let clip = artboardRegion(board, in: region)
                if clip != region { try apply(.replace, to: target, region: region) }
                if !clip.isEmpty {
                    try apply(.replace, to: target, region: clip, color: board.background.color.premultiplied)
                    try composite(node.children, into: target, region: clip)
                }
            } else {
                try apply(.replace, to: target, region: region)
                try composite(node.children, into: target, region: region)
            }
        case .solidColor(let color):
            let domain = fillDomain(node, shapingEffects: shapingEffects)
            if !styled && !domain.contains(region) { try apply(.replace, to: target, region: region) }
            let fill = region.intersection(domain)
            if !fill.isEmpty {
                try apply(styled ? .blend : .replace, to: target, region: fill,
                          color: color.premultiplied, layer: styled ? layer : nil)
            }
        case .gradientFill, .patternFill:
            let domain = fillDomain(node, shapingEffects: shapingEffects)
            if !styled && !domain.contains(region) { try apply(.replace, to: target, region: region) }
            let gradient = styles.fills[layer.id], pattern = styles.patterns[layer.id]
            guard gradient != nil || pattern != nil else { return }
            let visible = region.intersection(domain)
            guard !visible.isEmpty else { return }
            // Tiles are independent of siblings, masks, and partial composite regions.
            let tileGrid = styles.effectTiles
            for coord in TiledSurface.tileCoords(covering: tileGrid.documentRect(visible)) {
                let tile = tileGrid.covering(TiledSurface.tileRect(coord)).intersection(domain)
                let key = LayerStyleCache.TileKey(layer: layer.id, rect: tile, isFill: true)
                let source: CompositePlane
                if let cached = styles.lookup(key, dependencies: []) {
                    source = cached.source
                } else {
                    let compute = try computeEncoder()
                    if let gradient {
                        source = try stylePass.gradientTile(gradient, id: layer.id, region: tile, canvas: styles.documentBounds,
                                                            grid: cache.grid, compute: compute)
                    } else if let pattern {
                        source = try stylePass.patternTile(pattern, region: tile, canvas: styles.documentBounds,
                                                           grid: cache.grid, cache: styles, compute: compute)
                    } else { return }
                    compute.setComputePipelineState(pipeline)
                    styles.store(.init(source: source, masks: nil), for: key, dependencies: [])
                }
                try apply(styled ? .blend : .replace, from: source, to: target,
                          region: tile.intersection(visible), layer: styled ? layer : nil)
            }
        default:
            if !styled { try apply(.replace, to: target, region: region) }
            if node.hasTransformedRaster {
                if let warped = cache.transformedRasters[layer.id] {
                    let overlap = region.intersection(warped.bounds)
                    if !overlap.isEmpty {
                        try apply(styled ? .blend : .replace, from: warped.plane, to: target, region: overlap,
                                  layer: styled ? layer : nil)
                    }
                }
                return
            }
            guard let raster = layer.raster, let cached = cache.rasters[layer.id], !cached.tiles.isEmpty else { return }
            let grid = cache.grid
            let local = grid.documentRect(region).offsetBy(dx: -raster.offset.x, dy: -raster.offset.y)
            let possibleX = floorDiv(local.maxX - 1, Tile.size) - floorDiv(local.x, Tile.size) + 1
            let possibleY = floorDiv(local.maxY - 1, Tile.size) - floorDiv(local.y, Tile.size) + 1
            let coords = possibleX * possibleY < cached.tiles.count
                ? TiledSurface.tileCoords(covering: local) : Array(cached.tiles.keys)
            for coord in coords {
                guard let tile = cached.tiles[coord] else { continue }
                let tileRect = grid.tileRect(coord, offset: raster.offset)
                let overlap = region.intersection(tileRect)
                guard !overlap.isEmpty else { continue }
                try apply(styled ? .blend : .replace, from: tile, to: target, region: overlap,
                          layer: styled ? layer : nil, barrier: false)
            }
            encoder?.textureBarrier()
        }
    }

    private func fillDomain(_ node: RenderLayer, shapingEffects: Bool) -> IntRect {
        // A finite shaping mask gives procedural paint a source extent even beyond the canvas.
        if shapingEffects, let bounds = styles.finiteMaskBounds(for: node, shaping: true) {
            return cache.grid.covering(bounds)
        }
        return styles.canvas
    }

    private func artboardRegion(_ board: Artboard, in region: IntRect) -> IntRect {
        cache.grid.covering(board.rect.intersection(styles.documentBounds)).intersection(region)
    }

    private func withScratch(_ region: IntRect, format requested: MTLPixelFormat? = nil,
                             _ body: (CompositePlane) throws -> Void) throws {
        let size = region.size
        let format = requested ?? scratchFormat
        let key = ScratchKey(size: size, format: format)
        let texture: any MTLTexture
        if let cached = scratch[key]?.popLast() {
            texture = cached
        } else {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: size.width, height: size.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            let output: (any MTLTexture)?
            if case .metal4 = command { output = context.makeDisplayTexture(descriptor, usage: .scratch) }
            else { output = context.device.makeTexture(descriptor: descriptor) }
            guard let created = output else { throw RenderError.textureAllocation(size) }
            texture = created
            capture?.scratchTextureBytes += created.allocatedSize
        }
        defer { scratch[key, default: []].append(texture) }
        try body(CompositePlane(texture: texture, origin: region.origin))
    }

    private enum Operation: UInt32 { case blend, replace, opaque, mix, neutral, bitmap, unboundedAdjustmentMix, multiplyCoverage, content, cover, stack, fullStack, unclipCoverage }

    private func apply(_ operation: Operation, from source: CompositePlane? = nil,
                       to target: CompositePlane, region: IntRect, color: SIMD4<Float> = .zero,
                       layer: Layer? = nil, coverage: CompositePlane? = nil, mask explicitMask: LayerTextureCache.Mask? = nil,
                       barrier: Bool = true) throws {
        let mask = explicitMask ?? layer.flatMap { cache.masks[$0.id] }
        let mode = layer?.blendMode ?? .normal
        let fill = clamp(layer?.fillOpacity ?? 1, 0, 1)
        let maskDefinesShape = layer?.transparencyShapesLayer == false
        let neutral = fill < 1 || maskDefinesShape ? mode.fillNeutral : nil
        // Fill stays apart from the opacity where content is drawn at full coverage.
        let isStack = [.content, .cover, .stack, .fullStack].contains(operation)
        var knocksOut = false, exposed: CompositePlane.Reference?
        if operation == .blend, let knockout = layer?.activeKnockout, knockout != .none,
           case .reach(let group, let background) = target.knockouts {
            knocksOut = true
            exposed = knockout == .deep ? background : group
        }
        let byteSource = source?.tileFormat == .rgba8
        let roundByteSource = byteSource && !preciseReadback
        let fullAssociation = source?.tileFormat == .rgba16u || (byteSource && !roundByteSource)
        var uniforms = CompositeUniforms(
            color: color, origin: vector(region.origin), targetOrigin: vector(target.origin),
            sourceOrigin: vector(source?.origin ?? .zero),
            maskOrigin: vector(mask?.texture == nil ? .zero : mask?.rect.origin ?? .zero),
            coverageOrigin: vector(coverage?.origin ?? .zero),
            opacity: clamp((layer?.opacity ?? 1) * (neutral == nil && !knocksOut && !isStack ? fill : 1), 0, 1),
            maskDefault: mask?.defaultValue ?? 1,
            blendMode: mode.shaderIndex, operation: operation.rawValue,
            flags: (source == nil ? 0 : 1) | (mask == nil ? 0 : 2) | (mask?.texture == nil ? 0 : 4)
                | (coverage == nil ? 0 : 8) | (roundByteSource ? 16 : 0)
                | (source?.isConstant == true ? 32 : 0) | (fullAssociation ? 64 : 0) | (exposed == nil ? 0 : 128),
            dissolveSeed: mode == .dissolve ? layer.map { BlendMath.dissolveSeed($0.id) } ?? 0 : 0,
            gridFactor: UInt32(cache.grid.factor),
            fill: neutral == nil && !knocksOut && !isStack ? 1 : fill, fillNeutral: neutral ?? (knocksOut || isStack ? -1 : 0))
        let group = (operation == .blend || operation == .content) && !knocksOut && mode != .normal && mode != .passThrough && mode != .dissolve
            ? target.group : nil
        let below = knocksOut ? exposed : group?.below
        if let below { uniforms.backdropOrigin = vector(below.origin) }
        if let group { uniforms.groupFill = group.fill }
        if isStack, group != nil { uniforms.flags |= 128 }
        if maskDefinesShape && (isStack || (operation == .blend && neutral != nil && !knocksOut)) { uniforms.flags |= 256 }
        let compute = try computeEncoder()
        var dispatchPipeline = pipeline
        let floatMask = mask?.texture != nil
            && (preciseReadback || mask?.is16Bit == true || operation == .unboundedAdjustmentMix
                || operation == .multiplyCoverage || operation == .unclipCoverage)
        let kernel = isStack ? "chroma_composite_stack" : knocksOut ? "chroma_composite_knockout" : group != nil ? "chroma_composite_group_backdrop"
            : neutral != nil ? "chroma_composite_fill" : floatMask ? "chroma_composite_float_mask" : nil
        if let kernel {
            dispatchPipeline = try context.computePipeline(kernel)
            compute.setComputePipelineState(dispatchPipeline)
        }
        if knocksOut || isStack || group != nil { compute.setTexture(below?.texture ?? dummy, index: 4, residency: below?.residency) }
        compute.setTexture(target.texture, index: 0, residency: target.residency)
        compute.setTexture(source?.texture ?? dummy, index: 1, residency: source?.residency)
        compute.setTexture(mask?.texture ?? dummy, index: 2, residency: mask?.residency)
        compute.setTexture(coverage?.texture ?? dummy, index: 3, residency: coverage?.residency)
        try compute.setBytes(&uniforms, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
        dispatch(compute, pipeline: dispatchPipeline, size: region.size)
        if barrier { compute.textureBarrier() }
        if kernel != nil { compute.setComputePipelineState(pipeline) }
    }

    func updateMipmaps(_ levels: [any MTLTexture], dirty: IntRect) throws {
        guard levels.count > 1 else { return }
        let pipeline = try context.computePipeline("chroma_downsample")
        let compute = try computeEncoder()
        compute.setComputePipelineState(pipeline)
        var rect = dirty
        for index in 1..<levels.count {
            let input = levels[index - 1], output = levels[index]
            let x = rect.minX * output.width / input.width, y = rect.minY * output.height / input.height
            let right = (rect.maxX * output.width + input.width - 1) / input.width
            let bottom = (rect.maxY * output.height + input.height - 1) / input.height
            rect = IntRect(x: x, y: y, width: right - x, height: bottom - y)
            var origin = SIMD2(UInt32(x), UInt32(y))
            compute.setTexture(input, index: 0)
            compute.setTexture(output, index: 1)
            try compute.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
            dispatch(compute, pipeline: pipeline, size: rect.size)
            compute.textureBarrier()
        }
    }
}

private struct CompositeUniforms {
    var color: SIMD4<Float>
    var origin: SIMD2<Int32>
    var targetOrigin: SIMD2<Int32>
    var sourceOrigin: SIMD2<Int32>
    var maskOrigin: SIMD2<Int32>
    var coverageOrigin: SIMD2<Int32>
    var opacity: Float
    var maskDefault: Float
    var blendMode: Int32
    var operation: UInt32
    var flags: UInt32
    var dissolveSeed: UInt32
    var gridFactor: UInt32
    var fill: Float
    var fillNeutral: Float
    var backdropOrigin = SIMD2<Int32>.zero
    var groupFill: Float = 1
}

private func vector(_ origin: IntPoint) -> SIMD2<Int32> { SIMD2(Int32(origin.x), Int32(origin.y)) }
