import ChromaCore
import CoreGraphics
import Foundation

/// The box around the selected layers, or around a layer's selected pixels.
@MainActor
final class FreeTransform: TransformBox {
    let base: Document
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

    init(base: Document, layers: TransformLayers, source: IntRect, lifted: LiftedPixels?,
         regions: [IntRect?], mode: TransformMode = .scale, preparePreview: Bool = true,
         readout: TransformReadout? = nil) {
        self.base = base
        layerIDs = layers.members.map(\.id)
        snapExclusions = layers.selected.union(layerIDs)
        region = source
        self.lifted = lifted
        members = zip(layers.members, regions).map {
            TransformContent($0, bounds: $1, format: base.pixelFormat, lifted: lifted, preparePreview: preparePreview)
        }
        hasVectorContent = members.contains(where: \.isVector)
        super.init(source: source.cgRect, projectiveRefusal: members.lazy.compactMap(\.projectiveRefusal).first,
                   mode: mode, readout: readout)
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
        if show(proposed, in: ctx) { return true }
        if !matches(quad, proposed) { preferPermutation = previous }
        return false
    }

    override func refusal(of mapping: ImageMapping) -> String {
        invalidMappingReason(mapping) ?? "The transform exceeds the supported raster dimensions."
    }

    private func show(_ proposed: [CGPoint], in ctx: any ToolContext) -> Bool {
        guard !matches(proposed, quad),
              let mapping = ImageMapping(source: source, quad: proposed),
              let bounds = mapping.bounds(of: region),
              Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4) else { return false }
        if let reason = invalidMappingReason(mapping) {
            ctx.showMessage(reason)
            return false
        }
        quad = proposed
        let interpolation = ctx.options.selection.interpolation
        let nearest = interpolation == .nearestNeighbor || (preferPermutation && mapping.isPixelPermutation)
        let identity = !changed
        func sample(_ member: TransformContent) -> TransformPreview? {
            guard let previewSource = member.previewSource else { return nil }
            let destination = member.bounds == region ? bounds : mapping.bounds(of: member.bounds) ?? .zero
            return TransformPreview(source: previewSource, quad: quad, inverse: mapping.inverse,
                                    bounds: previewSource.bounds.isEmpty ? .zero : destination,
                                    linkedMaskBounds: member.mappedMaskBounds(mapping), nearest: nearest,
                                    isIdentity: identity,
                                    vectorAffine: previewSource.vectorContent != nil || member.movesPattern || member.movesPatternOverlay
                                        ? mapping.affine : nil)
                .includingVectorMaskBounds(previewSource.linkedVectorMaskBounds.flatMap { mapping.bounds(of: $0) })
        }
        if let first = members.first.flatMap(sample) {
            let layers = members.count == 1 ? first : first.includingLayers(members.dropFirst().compactMap(sample))
            let sample = layers.movingReferencePoint(to: reference.position(in: quad))
            if displayedQuad == nil { displayedQuad = source.corners }
            if ctx.setTransformPreview(sample) {
                self.sample = sample
                return true
            }
            displayedQuad = nil
        }
        // Reprojecting a shape belongs to commit even in contexts without a preview renderer.
        if members.count > 1 || (mapping.affine == nil && hasVectorContent) {
            ctx.invalidateOverlay()
            return true
        }
        return apply(ctx, interpolation: interpolation == .bicubic ? .bilinear : interpolation)
    }

    private func invalidMappingReason(_ mapping: ImageMapping, applyingSelection: Bool = false) -> String? {
        if mapping.affine == nil, let projectiveRefusal { return projectiveRefusal.reason }
        if applyingSelection { return nil }
        for member in members {
            if let mask = member.linkedMask, !mask.bounds.isEmpty, member.mappedMaskBounds(mapping) == nil {
                return "The transform exceeds the supported layer-mask dimensions."
            }
        }
        return nil
    }

    func apply(_ quad: [CGPoint], in ctx: any ToolContext, interpolation: Interpolation,
               selection: Selection? = nil, preferPermutation: Bool = false) -> Bool {
        guard let mapping = ImageMapping(source: source, quad: quad),
              let bounds = mapping.bounds(of: region),
              preferPermutation || Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4) else {
            ctx.showMessage("The transform exceeds the supported raster dimensions.")
            return false
        }
        self.quad = quad
        self.preferPermutation = preferPermutation
        return apply(ctx, interpolation: interpolation, selection: selection)
    }

    @discardableResult
    func apply(_ ctx: any ToolContext, interpolation: Interpolation, selection: Selection? = nil) -> Bool {
        appliedPermutation = false
        if !changed {
            if lastValidPreview {
                ctx.document = base
                ctx.invalidate(nil)
                ctx.invalidateOverlay()
            }
            return false
        }
        guard let mapping = ImageMapping(source: source, quad: quad) else { return false }
        if let reason = invalidMappingReason(mapping, applyingSelection: selection != nil) {
            ctx.showMessage(reason)
            return false
        }
        let commit = TransformCommit(base: base, members: members, mapping: mapping, quad: quad, lifted: lifted,
                                     interpolation: interpolation, preferPermutation: preferPermutation,
                                     selection: selection ?? lifted?.selection)
        switch commit.finish() {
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

    func didPresent(_ preview: TransformPreview) -> Bool {
        guard preview.source.id == members.first?.previewSource?.id, displayedQuad != preview.quad else { return false }
        displayedQuad = preview.quad
        return true
    }
}
