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
    let projectiveRefusal: TransformRefusal?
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
        if preparePreview {
            let raster = lifted?.floating ?? member.layer.raster ?? RasterContent(format: format)
            let vector = member.isVector && lifted == nil && raster.surface.format != .rgba16u ? member.layer.content : nil
            var source = TransformPreview.Source(layerID: id, raster: raster,
                                                    bounds: member.layer.kind == .patternFill ? .zero : bounds,
                                                    remainder: lifted?.remainder, selection: lifted?.selection,
                                                    vectorContent: vector,
                                                    linkedMaskBounds: linkedMask.map { $0.bounds.offset(by: $0.origin) })
            source.linkedVectorMaskBounds = lifted == nil ? member.linkedVectorMask?.bounds : nil
            previewSource = source
        } else {
            previewSource = nil
        }
    }

    func mappedMaskBounds(_ mapping: ImageMapping) -> IntRect? {
        guard let linkedMask else { return nil }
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
    let lifted: LiftedPixels?
    let interpolation: Interpolation
    let preferPermutation: Bool
    let selection: Selection?

    typealias Outcome = Result<(document: Document, exact: Bool), TransformRefusal>

    func finish() -> Outcome {
        TransformWorker.finish(layerCount: members.count) { apply() } ?? .failure(.rasterOrMaskLimit)
    }

    private func apply() -> Outcome {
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
                    VectorGeometry.apply(&layer, affine: affine, colorSpace: colorSpace, format: base.pixelFormat,
                                         interpolation: interpolation)
                } else if case .shape(let shape, _) = layer.content {
                    do throws(ShapeProjection.Failure) {
                        let projected = try ShapeProjection.project(shape, through: mapping.forward)
                        guard let cache = ShapeRenderer.checkedRender(projected, colorSpace: colorSpace,
                                                                       format: base.pixelFormat,
                                                                       maximumArea: max(67_108_864, base.size.area * 4))
                        else { refusal = .rasterOrMaskLimit; return }
                        layer.content = .shape(projected, rendered: cache)
                    } catch {
                        refusal = .projectiveShape(layer.name, error)
                        return
                    }
                } else if !member.bounds.isEmpty {
                    layer.withPixels { raster in
                        let format = raster.surface.format == .rgba16u || base.pixelFormat == .rgba16u
                            ? raster.surface.format : base.pixelFormat
                        guard let mapped = ImageResampler.raster(raster, source: member.bounds, mapping: mapping,
                                                                 interpolation: interpolation, format: format)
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
}

// Commands consume the finished edit before taking their own snapshot. Large sets run
// on one worker in order to keep resampler scratch bounded to one member at a time.
enum TransformWorker {
    private static let queue = DispatchQueue(label: "Chroma layer transform", qos: .userInitiated)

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
