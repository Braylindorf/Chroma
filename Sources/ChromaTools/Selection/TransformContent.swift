import ChromaCore
import CoreGraphics
import Foundation
import Synchronization

/// A captured member's source rectangle and linked mask. The rectangle is local to this
/// member in document coordinates, while all members use the same document-space mapping.
struct TransformContent: Sendable {
    let id: LayerID
    let bounds: IntRect
    let linkedMask: LayerMask?
    let isVector: Bool
    let movesPattern: Bool
    let movesPatternOverlay: Bool
    let projectiveRefusal, warpRefusal: TransformRefusal?
    let previewSource: TransformPreview.Source?

    init(_ member: TransformLayers.Member, bounds: IntRect?, format: PixelFormat,
         lifted: LiftedPixels?, preparePreview: Bool) {
        id = member.id
        let bounds = lifted?.sourceRect ?? bounds ?? .zero
        self.bounds = bounds
        linkedMask = lifted == nil ? member.linkedMask : nil
        isVector = member.isVector
        movesPattern = member.movesPattern
        movesPatternOverlay = member.movesPatternOverlay
        projectiveRefusal = member.projectiveRefusal
        warpRefusal = member.warpRefusal
        if preparePreview {
            let raster = lifted?.floating ?? member.layer.raster ?? RasterContent(format: format)
            let vector = member.isVector && lifted == nil && VectorGeometry.redraws(member.layer.content)
                ? member.layer.content : nil
            var source = TransformPreview.Source(layerID: id, raster: raster,
                                                    bounds: member.layer.kind == .patternFill ? .zero : bounds,
                                                    remainder: lifted?.remainder, selection: lifted?.selection,
                                                    vectorContent: vector,
                                                    linkedMaskBounds: linkedMask.map { $0.bounds.offset(by: $0.origin) })
            source.linkedMaskAdjustments = linkedMask?.adjustments ?? .standard
            if lifted == nil, let vector = member.linkedVectorMask {
                source.linkedVectorMaskOutline = (vector.bounds, vector.adjustments)
            }
            previewSource = source
        } else {
            previewSource = nil
        }
    }

    /// The commit scales feather isotropically, using the same center even when the mask extends beyond the box.
    func previewMaskAdjustments(_ mapping: ImageMapping, _ surface: WarpSurface?) -> MaskAdjustments {
        guard let mask = linkedMask, mask.adjustments.feather > 0 else { return linkedMask?.adjustments ?? .standard }
        let bounds = mask.bounds.offset(by: mask.origin)
        let scale = surface?.featherScale(at: bounds) ?? VectorMask.featherScale(of: mapping.forward, at: bounds)
        return mask.adjustments.scaled(by: scale)
    }

    func mappedMaskBounds(_ mapping: ImageMapping, _ surface: WarpSurface? = nil) -> IntRect? {
        guard let linkedMask else { return nil }
        if let surface {
            let part = surface.part(of: linkedMask.bounds.offset(by: linkedMask.origin))
            if part.isEmpty { return .zero }
            let bent = surface.restricted(to: part.cgRect).bounds
            return Double(bent.width) * Double(bent.height) <= 67_108_864 ? bent : nil
        }
        return Self.mappedMaskBounds(linkedMask, mapping: mapping)
    }

    static func mappedMaskBounds(_ mask: LayerMask, mapping: ImageMapping) -> IntRect? {
        let old = mask.bounds.offset(by: mask.origin)
        if old.isEmpty { return nil }
        if let delta = mapping.integerTranslation { return old.offset(by: delta) }
        // A linked mask can reach beyond the quad's convex source rectangle. Its bounds
        // cannot be represented when the projective denominator crosses zero inside it.
        if mapping.affine == nil {
            let (a, b, c) = mapping.forward.columns
            let w = old.cgRect.corners.map { a.z * $0.x + b.z * $0.y + c.z }
            guard w.allSatisfy({ $0 > 0 }) || w.allSatisfy({ $0 < 0 }) else { return nil }
        }
        guard let mapped = mapping.bounds(of: old),
              Double(mapped.width) * Double(mapped.height) <= 67_108_864 else { return nil }
        return mapped
    }
}

struct TransformCommit: Sendable {
    let base: Document
    let members: [TransformContent]
    let mapping: ImageMapping
    let quad: [CGPoint]
    /// Where everything goes when the box is bent.
    let surface: WarpSurface?
    let lifted: LiftedPixels?
    let interpolation: Interpolation
    let preferPermutation: Bool
    let selection: Selection?

    /// `exact`: committing the document has no colors left to bring into its mode.
    typealias Outcome = Result<(document: Document, exact: Bool), TransformRefusal>

    func finish() -> Outcome {
        TransformWorker.finish(layerCount: members.count) { apply() } ?? .failure(.rasterOrMaskLimit)
    }

    /// `shouldContinue` is asked before each member and between the blocks of its pixels. Text, shapes, masks and a lifted
    /// selection are finished once begun. The outcome of a commit that was told to stop means nothing.
    fileprivate func apply(shouldContinue: () -> Bool = { true }) -> Outcome {
        guard shouldContinue() else { return .failure(.rasterOrMaskLimit) }
        if let surface { return bend(by: surface, shouldContinue: shouldContinue) }
        var document = base
        if preferPermutation, let permutation = PixelPermutation(mapping), selection?.isHardEdged != false {
            for member in members {
                guard let mapped = ImageOps.permuteLayer(document, id: member.id, with: permutation, selection: selection)
                else { return .failure(.rasterOrMaskLimit) }
                document = mapped
            }
            return .success((document, true))
        }
        if let lifted {
            lifted.apply(to: &document, quad: quad, mapping: mapping, interpolation: interpolation)
            return .success((document, false))
        }
        let colorSpace = base.colorSpace
        let affine = mapping.affine
        if affine == nil, let refusal = members.lazy.compactMap(\.projectiveRefusal).first {
            return .failure(refusal)
        }
        for member in members {
            guard shouldContinue() else { return .failure(.rasterOrMaskLimit) }
            var refusal: TransformRefusal?
            document.updateLayer(member.id) { layer in
                if let affine, !layer.mapPatternOverlay(by: affine, linkedOnly: true) {
                    refusal = .rasterOrMaskLimit
                    return
                }
                if member.movesPattern, let affine {
                    guard layer.mapPatternFill(by: affine, linkedOnly: true) else {
                        refusal = .rasterOrMaskLimit
                        return
                    }
                } else if member.isVector, let affine {
                    guard VectorGeometry.apply(&layer, affine: affine, colorSpace: colorSpace, format: base.pixelFormat,
                                               interpolation: interpolation) else { refusal = .rasterOrMaskLimit; return }
                } else if case .shape(let shape, _) = layer.content {
                    do throws(ShapeProjection.Failure) {
                        let projected = try ShapeProjection.project(shape, through: mapping.forward)
                        guard let cache = render(projected) else { refusal = .rasterOrMaskLimit; return }
                        layer.content = .shape(projected, rendered: cache)
                    } catch {
                        refusal = .projectiveShape(layer.name, error)
                        return
                    }
                } else if !member.bounds.isEmpty {
                    layer.withPixels { raster in
                        guard let mapped = ImageResampler.raster(raster, source: member.bounds, mapping: mapping,
                                                                 interpolation: interpolation, format: format(for: raster),
                                                                 shouldContinue: shouldContinue)
                        else { refusal = .rasterOrMaskLimit; return }
                        raster = mapped
                    }
                }
                guard refusal == nil, VectorMaskGeometry.apply(&layer, mapping: mapping, linkedOnly: true) else {
                    refusal = .rasterOrMaskLimit
                    return
                }
                if var mask = member.linkedMask {
                    ImageOps.mapMask(&mask, mapping: mapping, interpolation: interpolation)
                    layer.mask = mask
                }
            }
            if let refusal { return .failure(refusal) }
        }
        return .success((document, false))
    }

    private func bend(by surface: WarpSurface, shouldContinue: () -> Bool) -> Outcome {
        var document = base
        if let lifted {
            lifted.bend(in: &document, by: surface, interpolation: interpolation)
            return .success((document, false))
        }
        for member in members {
            guard shouldContinue() else { return .failure(.rasterOrMaskLimit) }
            var refusal: TransformRefusal?
            document.updateLayer(member.id) { layer in
                if case .shape(let shape, _) = layer.content {
                    do throws(WarpSurface.Failure) {
                        let bent = try surface.bend(shape)
                        guard let cache = render(bent) else { refusal = .rasterOrMaskLimit; return }
                        layer.content = .shape(bent, rendered: cache)
                    } catch {
                        refusal = .warpedShape(layer.name, error)
                        return
                    }
                } else if member.isVector || member.movesPattern {
                    refusal = member.warpRefusal
                    return
                } else if !member.bounds.isEmpty {
                    layer.withPixels { raster in
                        guard let bent = WarpResampler.raster(raster, source: member.bounds, surface: surface,
                                                              interpolation: interpolation, format: format(for: raster),
                                                              shouldContinue: shouldContinue)
                        else { refusal = .rasterOrMaskLimit; return }
                        raster = bent
                    }
                }
                guard refusal == nil, VectorMaskGeometry.bend(&layer, by: surface) else {
                    refusal = refusal ?? .rasterOrMaskLimit
                    return
                }
                if let mask = member.linkedMask {
                    layer.mask = WarpResampler.mask(mask, surface: surface, interpolation: interpolation)
                }
            }
            if let refusal { return .failure(refusal) }
        }
        return .success((document, false))
    }

    private func render(_ shape: ShapeContent) -> RasterContent? {
        ShapeRenderer.checkedRender(shape, colorSpace: base.colorSpace, format: base.pixelFormat,
                                    maximumArea: max(67_108_864, base.size.area * 4))
    }

    private func format(for raster: RasterContent) -> PixelFormat { Self.format(for: raster, in: base) }

    /// The format a resampled raster is stored in.
    static func format(for raster: RasterContent, in document: Document) -> PixelFormat {
        raster.surface.format == .rgba16u || document.pixelFormat == .rgba16u ? raster.surface.format : document.pixelFormat
    }
}

// Commands consume the finished edit before taking their own snapshot. Large sets run
// on one worker in order to keep resampler scratch bounded to one member at a time.
enum TransformWorker {
    static let queue = DispatchQueue(label: "Chroma layer transform", qos: .userInitiated)

    static func finish<Output: Sendable>(layerCount: Int, _ operation: @escaping @Sendable () -> Output?) -> Output? {
        if layerCount == 1 { return operation() }
        let finished = DispatchGroup()
        let result = Mutex<Output?>(nil)
        queue.async(group: finished) {
            let value = operation()
            result.withLock { $0 = value }
        }
        finished.wait()
        return result.withLock { $0 }
    }
}

/// One commit on the transform worker. It reports on the main actor when it is done, and a command that can't wait for
/// that takes the outcome with `wait()`.
final class TransformJob: Sendable {
    private let group = DispatchGroup()
    private let outcome = Mutex<TransformCommit.Outcome?>(nil)
    private let cancelled = Atomic(false)

    init(_ commit: TransformCommit, notify: @escaping @MainActor @Sendable (TransformJob) -> Void) {
        TransformWorker.queue.async(group: group) { [self] in
            var result = commit.apply { !cancelled.load(ordering: .relaxed) }
            if case .success(var made) = result, !made.exact, !cancelled.load(ordering: .relaxed) {
                // Committing would bring a Grayscale or Bitmap document's new pixels into its colors on the main actor.
                _ = made.document.constrainEdits(since: commit.base)
                made.exact = true
                result = .success(made)
            }
            outcome.withLock { $0 = result }
        }
        group.notify(queue: .main) { [self] in MainActor.assumeIsolated { notify(self) } }
    }

    func cancel() { cancelled.store(true, ordering: .relaxed) }

    func wait() -> TransformCommit.Outcome {
        group.wait()
        return outcome.withLock { $0 } ?? .failure(.rasterOrMaskLimit)
    }
}
