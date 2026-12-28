import ChromaCore
import CoreGraphics
import Foundation

/// The box around the selected layers, or around a layer's selected pixels.
@MainActor
final class FreeTransform: TransformBox {
    /// The source pixels stay fixed. Group disclosure follows the Layers panel through commit.
    var base: Document
    let layerIDs: [LayerID]
    let snapExclusions: Set<LayerID>
    let lifted: LiftedPixels?
    /// `source` in whole pixels.
    private let region: IntRect
    private let hasVectorContent: Bool
    private var preferPermutation = false
    private(set) var appliedPermutation = false
    private var lastValidPreview = false
    private let members: [TransformContent]
    private var sample: TransformPreview?
    private let layers: TransformLayers
    private let regions: [IntRect?]
    var warp = Warp()
    var bending: Bending?
    /// The grid on screen, when it trails the box.
    private(set) var displayedGrid: WarpSurface?

    init(base: Document, layers: TransformLayers, source: IntRect, lifted: LiftedPixels?,
         regions: [IntRect?], mode: TransformMode = .scale, preparePreview: Bool = true,
         readout: TransformReadout? = nil) {
        self.base = base
        layerIDs = layers.members.map(\.id)
        snapExclusions = layers.selected.union(layerIDs)
        region = source
        self.layers = layers
        self.regions = regions
        self.lifted = lifted
        members = zip(layers.members, regions).map {
            TransformContent($0, bounds: $1, format: base.pixelFormat, lifted: lifted, preparePreview: preparePreview)
        }
        hasVectorContent = members.contains(where: \.isVector)
        super.init(source: source.cgRect, projectiveRefusal: members.lazy.compactMap(\.projectiveRefusal).first,
                   mode: mode, readout: readout)
    }

    override var movesSelection: Bool { lifted != nil }

    /// Why a grid over the box would lose a part of what it bends.
    private(set) lazy var warpRefusal = lifted == nil ? layers.warpRefusal(regions, in: region) : nil

    /// The box's grid where the box is.
    var grid: WarpSurface? {
        ImageMapping(source: source, quad: quad).flatMap { WarpSurface(warp.patch, over: source, through: $0.forward) }
    }

    var isBent: Bool { !warp.patch.isIdentity }
    override var changed: Bool { super.changed || isBent }

    override func setMode(_ mode: TransformMode, in ctx: any ToolContext) {
        guard mode != self.mode else { return }
        let grid = mode == .warp ? grid : nil
        if mode == .warp, let refusal = warpRefusal ?? (grid == nil ? .warpHorizon : nil) {
            ctx.showMessage(refusal.reason)
            return
        }
        super.setMode(mode, in: ctx)
        guard let shown = sample?.showing(grid: grid) else { return }
        sample = shown
        _ = ctx.setTransformPreview(shown)
    }

    override func referenceMoved(_ ctx: any ToolContext) {
        guard let moved = sample?.movingReferencePoint(to: reference.position(in: quad)) else { return }
        sample = moved
        _ = ctx.setTransformPreview(moved)
    }

    @discardableResult
    override func present(_ proposed: [CGPoint], wholePixels: Bool? = nil, in ctx: any ToolContext) -> Bool {
        let previous = preferPermutation
        if let wholePixels { preferPermutation = wholePixels }
        if show(proposed, warp, in: ctx) { return true }
        if !matches(quad, proposed) { preferPermutation = previous }
        return false
    }

    override func refusal(of mapping: ImageMapping) -> String {
        let surface = WarpSurface(warp.patch, over: source, through: mapping.forward)
        if surface == nil, mode == .warp || isBent { return TransformRefusal.warpHorizon.reason }
        return invalidMappingReason(mapping, isBent ? surface : nil) ?? "The transform exceeds the supported raster dimensions."
    }

    /// Puts the box at `proposed`, bent by `next`, and shows it.
    func show(_ proposed: [CGPoint], _ next: Warp, in ctx: any ToolContext) -> Bool {
        guard next != warp || !matches(proposed, quad),
              let mapping = ImageMapping(source: source, quad: proposed) else { return false }
        let grid = WarpSurface(next.patch, over: source, through: mapping.forward)
        if grid == nil, mode == .warp || !next.patch.isIdentity {
            ctx.showMessage(TransformRefusal.warpHorizon.reason)
            return false
        }
        let surface = next.patch.isIdentity ? nil : grid
        guard let bounds = surface?.bounds ?? mapping.bounds(of: region),
              Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4) else { return false }
        if let reason = invalidMappingReason(mapping, surface) {
            ctx.showMessage(reason)
            return false
        }
        quad = proposed
        warp = next
        let interpolation = ctx.options.selection.interpolation
        let permutation = surface == nil && mapping.isPixelPermutation
        let nearest = interpolation == .nearestNeighbor || (preferPermutation && permutation)
        let identity = !changed
        func sample(_ member: TransformContent) -> TransformPreview? {
            guard let previewSource = member.previewSource else { return nil }
            func placed(_ rect: IntRect) -> IntRect? {
                guard let surface else { return mapping.bounds(of: rect) }
                let part = surface.part(of: rect)
                return part.isEmpty ? .zero : surface.restricted(to: part.cgRect).bounds
            }
            let destination = member.bounds == region ? bounds : placed(member.bounds) ?? .zero
            let vectorMaskBounds = previewSource.linkedVectorMaskOutline.flatMap { outline in
                placed(outline.bounds).map { rect in
                    let scale = surface?.featherScale(at: outline.bounds)
                        ?? VectorMask.featherScale(of: mapping.forward, at: outline.bounds)
                    return outline.adjustments.scaled(by: scale).expanded(rect)
                }
            }
            // VectorGeometry also permutes exact 16-bit caches when the gesture didn't request a discrete turn.
            let preserve = permutation && member.isVector && lifted == nil
                && (preferPermutation || previewSource.raster.surface.format == .rgba16u)
            return TransformPreview(source: previewSource, quad: quad, inverse: mapping.inverse,
                                    bounds: previewSource.bounds.isEmpty ? .zero : destination,
                                    linkedMaskBounds: member.mappedMaskBounds(mapping, surface), nearest: nearest || preserve,
                                    isIdentity: identity,
                                    vectorAffine: surface == nil && (preserve || previewSource.vectorContent != nil || member.movesPattern || member.movesPatternOverlay)
                                        ? mapping.affine : nil, preservesVectorPixels: preserve)
                .adjustingLinkedMask(member.previewMaskAdjustments(mapping, surface))
                .includingVectorMaskBounds(vectorMaskBounds)
                .warped(by: surface)
        }
        if let first = members.first.flatMap(sample) {
            let layers = members.count == 1 ? first : first.includingLayers(members.dropFirst().compactMap(sample))
            let sample = layers.movingReferencePoint(to: reference.position(in: quad)).showing(grid: mode == .warp ? grid : nil)
            if displayedQuad == nil { displayedQuad = source.corners }
            if ctx.setTransformPreview(sample) {
                self.sample = sample
                return true
            }
            displayedQuad = nil
        }
        // Reprojecting a shape belongs to commit even in contexts without a preview renderer.
        if members.count > 1 || surface != nil || (mapping.affine == nil && hasVectorContent) {
            ctx.invalidateOverlay()
            return true
        }
        return apply(ctx, interpolation: interpolation == .bicubic ? .bilinear : interpolation)
    }

    private func invalidMappingReason(_ mapping: ImageMapping, _ surface: WarpSurface?, applyingSelection: Bool = false) -> String? {
        if mapping.affine == nil, let projectiveRefusal { return projectiveRefusal.reason }
        if applyingSelection { return nil }
        for member in members {
            if let mask = member.linkedMask, !mask.bounds.isEmpty, member.mappedMaskBounds(mapping, surface) == nil {
                return "The transform exceeds the supported layer-mask dimensions."
            }
        }
        return nil
    }

    func apply(_ quad: [CGPoint], warp: Warp = Warp(), in ctx: any ToolContext, interpolation: Interpolation,
               selection: Selection? = nil, preferPermutation: Bool = false) -> Bool {
        let warp = warp.fitted(to: source.size)
        guard let mapping = ImageMapping(source: source, quad: quad),
              let bounds = warp.patch.isIdentity ? mapping.bounds(of: region)
                : WarpSurface(warp.patch, over: source, through: mapping.forward)?.bounds,
              preferPermutation || Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4) else {
            ctx.showMessage("The transform exceeds the supported raster dimensions.")
            return false
        }
        self.quad = quad
        self.warp = warp
        self.preferPermutation = preferPermutation
        return apply(ctx, interpolation: interpolation, selection: selection)
    }

    /// The most pixels an apply reads and writes inside the event. Each takes 5 to 9 ns at any depth, so the event takes
    /// about 2 ms. That is a layer of some 360 × 360 pixels resampled at its own size.
    static let inlinePixels = 262_144

    /// The sample to leave on the canvas while a worker applies the box, or nil when applying it inside the event is quick:
    /// there are few pixels to make. A bent box is resampled on the CPU, which takes that long for 40 × 40 pixels already.
    var previewWhileApplying: TransformPreview? {
        guard let sample, changed, let mapping = ImageMapping(source: source, quad: quad) else { return nil }
        if isBent { return sample.hidingHandles() }
        // A lifted selection rewrites the mask of the whole canvas.
        let pixels = ([sample] + sample.additionalLayers).reduce(lifted?.selection.size.area ?? 0) { sum, layer in
            if keepsSamples(layer, mapping) { return sum }
            let before = layer.source, masks = (before.linkedMaskBounds?.area ?? 0) + (layer.linkedMaskBounds?.area ?? 0)
            return sum + before.bounds.area + layer.bounds.area + masks
        }
        return pixels > Self.inlinePixels ? sample.hidingHandles() : nil
    }

    /// Whether applying a box that isn't bent only gives the layer's stored samples other places. Lifted pixels are
    /// composited with those that stayed, and text and shapes are drawn again unless their stored pixels are kept.
    private func keepsSamples(_ layer: TransformPreview, _ mapping: ImageMapping) -> Bool {
        guard lifted == nil else { return false }
        if preferPermutation, mapping.isPixelPermutation { return true }
        let raster = layer.source.raster
        return mapping.integerTranslation != nil && (layer.source.vectorContent == nil || layer.preservesVectorPixels)
            && TransformCommit.format(for: raster, in: base) == raster.surface.format
    }

    @discardableResult
    func apply(_ ctx: any ToolContext, interpolation: Interpolation, selection: Selection? = nil) -> Bool {
        guard let commit = makeCommit(ctx, interpolation: interpolation, selection: selection) else { return false }
        return accept(commit.finish(), in: ctx)
    }

    /// The work that puts the layers where the box is, or nil when there is none or the box can't be applied.
    func makeCommit(_ ctx: any ToolContext, interpolation: Interpolation, selection: Selection? = nil) -> TransformCommit? {
        appliedPermutation = false
        if !changed {
            if lastValidPreview {
                ctx.document = base
                ctx.invalidate(nil)
                ctx.invalidateOverlay()
            }
            return nil
        }
        guard let mapping = ImageMapping(source: source, quad: quad) else { return nil }
        let surface = isBent ? grid : nil
        if isBent, surface == nil {
            ctx.showMessage(TransformRefusal.warpHorizon.reason)
            return nil
        }
        if let reason = invalidMappingReason(mapping, surface, applyingSelection: selection != nil) {
            ctx.showMessage(reason)
            return nil
        }
        return TransformCommit(base: base, members: members, mapping: mapping, quad: quad, surface: surface, lifted: lifted,
                               interpolation: interpolation, preferPermutation: preferPermutation,
                               selection: selection ?? lifted?.selection)
    }

    /// Shows the document a commit made, or says why it made none.
    func accept(_ outcome: TransformCommit.Outcome, in ctx: any ToolContext) -> Bool {
        switch outcome {
        case .success(let result):
            appliedPermutation = result.exact
            publish(result.document, in: ctx)
            return true
        case .failure(let refusal):
            if lastValidPreview {
                ctx.document = base
                ctx.invalidate(nil)
            }
            ctx.showMessage(refusal.reason)
            return false
        }
    }

    private func publish(_ doc: Document, in ctx: any ToolContext) {
        lastValidPreview = true
        ctx.document = doc
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
    }

    // MARK: The grid

    override func mouseDown(_ point: CGPoint, zoom: Double, option: Bool = false, snapper: Snapper? = nil) {
        if mode == .warp { pressGrid(point, zoom: zoom, snapper: snapper) } else {
            super.mouseDown(point, zoom: zoom, option: option, snapper: snapper)
        }
    }

    override func update(_ event: ToolEvent, _ ctx: any ToolContext) {
        if mode == .warp { dragGrid(event, ctx) } else { super.update(event, ctx) }
    }

    override func endDrag() {
        releaseGrid()
        super.endDrag()
    }

    override func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard var event = bending?.lastEvent else { return super.modifiersChanged(modifiers, ctx) }
        event.modifiers = modifiers
        dragGrid(event, ctx)
    }

    override func overlay(zoom: Double) -> [OverlayItem] {
        (mode == .warp ? gridOverlay() : nil) ?? super.overlay(zoom: zoom)
    }

    override var warpStyle: WarpStyle { warp.style }

    override var numbers: TransformNumbers {
        var numbers = super.numbers
        numbers.bend = warp.bend
        numbers.horizontalDistortion = warp.horizontal
        numbers.verticalDistortion = warp.vertical
        return numbers
    }

    @discardableResult
    override func set(_ field: TransformField, to entered: Double, in ctx: any ToolContext) -> Bool {
        guard field.bends else { return super.set(field, to: entered, in: ctx) }
        guard entered.isFinite, warp.style.isPreset else { return false }
        var next = numbers
        next[field] = clamp(TransformNumbers.shown(entered, field), -100, 100)
        return setWarp(Warp(warp.style, bend: next.bend, horizontal: next.horizontalDistortion, vertical: next.verticalDistortion,
                            size: source.size), in: ctx)
    }

    override func setWarpStyle(_ style: WarpStyle, in ctx: any ToolContext) {
        guard mode == .warp, style != warp.style else { return }
        let next: Warp
        switch style {
        case .flat: next = Warp()
        case .custom: next = Warp(dragged: warp.patch)
        default:
            let starts = !warp.style.isPreset
            next = Warp(style, bend: starts ? WarpStyle.firstBend : warp.bend, horizontal: warp.horizontal, vertical: warp.vertical,
                        size: source.size)
        }
        setWarp(next, in: ctx)
    }

    override func repeatOperation(interpolation: Interpolation) -> TransformRepeat? {
        let placing = super.repeatOperation(interpolation: interpolation)
        return isBent ? placing?.bending(warp, interpolation: interpolation) : placing
    }

    func didPresent(_ preview: TransformPreview) -> Bool {
        guard preview.source.id == members.first?.previewSource?.id,
              displayedQuad != preview.quad || displayedGrid != preview.grid else { return false }
        displayedQuad = preview.quad
        displayedGrid = preview.grid
        return true
    }
}
