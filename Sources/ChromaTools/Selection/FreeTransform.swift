import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class FreeTransform {
    enum Manipulation {
        case move, rotate, handle(Int)
    }

    struct Drag {
        var from: CGPoint
        var quad: [CGPoint]
        var mode: Manipulation
        var lastEvent: ToolEvent?
    }

    let base: Document
    let id: LayerID
    let source: IntRect
    let lifted: LiftedPixels?
    let isVector: Bool
    var quad: [CGPoint]
    private(set) var mode: TransformMode
    private var preferPermutation = false
    private var quarterTurns: Int? = 0
    private(set) var appliedPermutation = false
    var drag: Drag?
    private var lastValidPreview = false
    private let previewSource: TransformPreview.Source?
    private let linkedMask: LayerMask?
    private var displayedQuad: [CGPoint]?
    /// Snapping for the current drag (collected at mouse-down, without the layer being transformed).
    private var snapper: Snapper?
    private(set) var snapFeedback: SnapFeedback?

    init(base: Document, layer: Layer, source: IntRect, lifted: LiftedPixels?, mode: TransformMode = .scale) {
        self.base = base
        self.id = layer.id
        self.source = source
        self.lifted = lifted
        self.mode = mode
        let vectorLayer = layer.kind == .text || layer.kind == .shape
        isVector = vectorLayer
        quad = source.cgRect.corners
        let raster = lifted?.floating ?? layer.raster
        previewSource = raster.map {
            let vectorContent = vectorLayer && lifted == nil && $0.surface.format != .rgba16u ? layer.content : nil
            return TransformPreview.Source(layerID: layer.id, raster: $0, bounds: source,
                                           remainder: lifted?.remainder, selection: lifted?.selection,
                                           vectorContent: vectorContent)
        }
        linkedMask = lifted == nil && layer.mask?.isLinked == true ? layer.mask : nil
    }

    var changed: Bool { !matches(quad, source.cgRect.corners) }

    func setMode(_ mode: TransformMode) {
        guard mode != self.mode else { return }
        endDrag()
        self.mode = mode
    }

    func turn(_ turn: LayerTurn, in ctx: any ToolContext) {
        endDrag()
        let affine = turn.affine(for: quad)
        let proposed = quad.map { $0.applying(affine) }
        let previousPreference = preferPermutation
        preferPermutation = true
        if !present(proposed, in: ctx) {
            preferPermutation = previousPreference
        } else if let count = quarterTurns {
            let steps = turn == .half ? 2 : turn == .clockwise90 ? 1 : 3
            quarterTurns = (count + steps) % 4
        }
        ctx.invalidateOverlay()
    }

    func repeatOperation(interpolation: Interpolation) -> TransformRepeat? {
        switch quarterTurns {
        case 1: return .turn(.clockwise90)
        case 2: return .turn(.half)
        case 3: return .turn(.counterClockwise90)
        default:
            guard let mapping = ImageMapping(source: source, quad: quad) else { return nil }
            return TransformRepeat(source: source, mapping: mapping, interpolation: interpolation)
        }
    }

    func mouseDown(_ point: CGPoint, zoom: Double, snapper: Snapper? = nil) {
        self.snapper = snapper
        snapFeedback = nil
        let visible = displayedQuad ?? quad
        let handles = BoxHandles.points(visible)
        let mode: Manipulation
        if TransformPreview.rotationHandle(for: visible, zoom: zoom).distance(to: point) * zoom <= 8 {
            mode = .rotate
        } else if let handle = BoxHandles.hit(point, among: handles, zoom: zoom) {
            mode = .handle(handle)
        } else {
            mode = closedPath(visible).contains(point) ? .move : .rotate
        }
        drag = Drag(from: point, quad: quad, mode: mode)
    }

    func endDrag() {
        drag = nil
        snapper = nil
        snapFeedback = nil
    }

    func update(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let drag else { return }
        self.drag?.lastEvent = event
        let proposed: [CGPoint]
        var delta = event.location - drag.from
        let zoom = ctx.viewport.zoom
        var feedback: SnapFeedback?
        var manipulation = drag.mode
        if mode == .rotate {
            if case .handle = manipulation, event.modifiers.contains(.command) || event.modifiers.contains(.option) {
                // Command deforms a handle and Option scales about the center.
            } else {
                manipulation = .rotate
            }
        }
        switch manipulation {
        case .move:
            if let snapper {
                if !event.modifiers.disablesSnapping {
                    delta = delta + snapper.offset(for: boundingRect(drag.quad.map { $0 + delta }), zoom: zoom)
                }
                feedback = snapper.feedback(for: boundingRect(drag.quad.map { $0 + delta }))
            }
            proposed = drag.quad.map { $0 + delta }
        case .rotate:
            let center = drag.quad.reduce(.zero, +) * 0.25
            let from = drag.from - center, to = event.location - center
            guard (from.length > 0.001 || mode == .rotate), to.length > 0.001 else { return }
            var angle = atan2(to.y, to.x) - atan2(from.y, from.x)
            if event.modifiers.contains(.shift) {
                let snap = Double.pi / 12
                let current = edgeAngle(drag.quad)
                angle = ((current + angle) / snap).rounded() * snap - current
            }
            let rotation = CGAffineTransform(rotationAngle: angle)
            proposed = drag.quad.map { center + ($0 - center).applying(rotation) }
        case .handle(let index):
            let handleOnQuad = BoxHandles.points(drag.quad)[index]
            let legacyScale = event.modifiers.contains(.shift) || event.modifiers.contains(.option)
            let deformation = event.modifiers.contains(.command) || (!legacyScale && mode != .scale)
            if let snapper, !event.modifiers.disablesSnappingControlOnly {
                // Corners snap on both axes; edge handles only along the axis they move (unrotated boxes).
                let aligned = abs(sin(edgeAngle(drag.quad))) < 1e-6
                let corner = index.isMultiple(of: 2)
                let horizontalEdge = index == 1 || index == 5
                let target = snapper.snap(handleOnQuad + delta, zoom: zoom,
                                          x: corner || (aligned && !horizontalEdge), y: corner || (aligned && horizontalEdge))
                delta = target - handleOnQuad
            }
            if deformation {
                let command = event.modifiers.contains(.command)
                let perspective = index.isMultiple(of: 2)
                    && (command ? event.modifiers.contains([.option, .shift]) : mode == .perspective)
                if isVector && perspective {
                    ctx.showMessage("Perspective requires a pixel layer.")
                    return
                }
                let handle = !command && mode == .skew && index.isMultiple(of: 2)
                    ? skewEdge(of: index, on: drag.quad, delta: delta) : index
                proposed = distort(drag.quad, index: handle, delta: delta, perspective: perspective)
            } else {
                proposed = scale(drag, index: index, delta: delta, modifiers: event.modifiers)
            }
        }
        if case .handle(let index) = manipulation, let snapper {
            feedback = snapper.feedback(forPoint: BoxHandles.points(proposed)[index])
        }
        if feedback != snapFeedback {
            snapFeedback = feedback
            ctx.invalidateOverlay()
        }
        if present(proposed, in: ctx) { quarterTurns = nil }
    }

    @discardableResult
    private func present(_ proposed: [CGPoint], in ctx: any ToolContext) -> Bool {
        guard !matches(proposed, quad),
              let mapping = ImageMapping(source: source, quad: proposed),
              let bounds = mapping.bounds(of: source),
              Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4) else { return false }
        guard ImageOps.canMapExactMask(linkedMask, mapping: mapping) else {
            ctx.showMessage("The transform exceeds the supported layer-mask dimensions.")
            return false
        }
        quad = proposed
        let interpolation = ctx.options.selection.interpolation
        if let previewSource {
            let maskBounds = linkedMask.flatMap { mask -> IntRect? in
                let old = mask.bounds.offset(by: mask.origin)
                if let delta = mapping.integerTranslation { return old.offset(by: delta) }
                guard let mapped = mapping.bounds(of: old),
                      Double(mapped.width) * Double(mapped.height) <= 67_108_864 else { return nil }
                return mapped
            }
            let sample = TransformPreview(source: previewSource, quad: quad, inverse: mapping.inverse, bounds: bounds,
                                          linkedMaskBounds: maskBounds, nearest: interpolation == .nearestNeighbor || (preferPermutation && mapping.isPixelPermutation),
                                          isIdentity: !changed,
                                          vectorAffine: previewSource.vectorContent == nil ? nil : mapping.affine)
            if displayedQuad == nil { displayedQuad = source.cgRect.corners }
            if ctx.setTransformPreview(sample) { return true }
            displayedQuad = nil
        }
        return apply(ctx, interpolation: interpolation == .bicubic ? .bilinear : interpolation)
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard var event = drag?.lastEvent else { return }
        event.modifiers = modifiers
        update(event, ctx)
    }

    private func matches(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        zip(a, b).allSatisfy { $0.distance(to: $1) < 1e-8 }
    }

    func apply(_ quad: [CGPoint], in ctx: any ToolContext, interpolation: Interpolation) -> Bool {
        guard let mapping = ImageMapping(source: source, quad: quad),
              let bounds = mapping.bounds(of: source),
              Double(bounds.width) * Double(bounds.height) <= max(67_108_864, Double(base.size.area) * 4),
              ImageOps.canMapExactMask(linkedMask, mapping: mapping) else {
            ctx.showMessage("The transform exceeds the supported raster or mask dimensions.")
            return false
        }
        self.quad = quad
        return apply(ctx, interpolation: interpolation)
    }

    @discardableResult
    func apply(_ ctx: any ToolContext, interpolation: Interpolation) -> Bool {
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
        if preferPermutation, let permutation = PixelPermutation(mapping), lifted?.selection.isHardEdged != false {
            guard let doc = ImageOps.permuteLayer(base, id: id, with: permutation, selection: lifted?.selection) else {
                ctx.showMessage("The transform exceeds the supported raster or mask dimensions.")
                return false
            }
            appliedPermutation = true
            publish(doc, in: ctx)
            return true
        }
        var doc = base
        var valid = true
        if let lifted {
            lifted.apply(to: &doc, quad: quad, mapping: mapping, interpolation: interpolation)
        } else {
            doc.updateLayer(id) { layer in
                if isVector, let affine = mapping.affine {
                    VectorGeometry.apply(&layer, affine: affine, colorSpace: base.colorSpace, format: base.pixelFormat,
                                         interpolation: interpolation)
                } else {
                    layer.withPixels {
                        let format = $0.surface.format == .rgba16u || base.pixelFormat == .rgba16u
                            ? $0.surface.format : base.pixelFormat
                        if let result = ImageResampler.raster($0, source: source, mapping: mapping,
                                                             interpolation: interpolation, format: format) { $0 = result }
                        else if format == .rgba16u { valid = false }
                    }
                }
                if var mask = layer.mask, mask.isLinked {
                    ImageOps.mapMask(&mask, mapping: mapping, interpolation: interpolation)
                    layer.mask = mask
                }
            }
        }
        guard valid else {
            ctx.document = base
            ctx.invalidate(nil)
            ctx.showMessage("The transform exceeds the supported raster dimensions.")
            return false
        }
        publish(doc, in: ctx)
        return true
    }

    private func publish(_ doc: Document, in ctx: any ToolContext) {
        lastValidPreview = true
        ctx.document = doc
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
    }

    func didPresent(_ preview: TransformPreview) -> Bool {
        guard preview.source.id == previewSource?.id, displayedQuad != preview.quad else { return false }
        displayedQuad = preview.quad
        return true
    }

    func overlay(zoom: Double) -> [OverlayItem] {
        let quad = displayedQuad ?? quad
        let handles = BoxHandles.points(quad)
        let rotation = TransformPreview.rotationHandle(for: quad, zoom: zoom)
        let width = quad[0].distance(to: quad[1])
        let height = quad[0].distance(to: quad[3])
        return [
            .path(closedPath(quad), .solid), .line(from: handles[1], to: rotation, .solid),
            .handles(handles + [rotation]),
            .label(geometryLabel(CGSize(width: width, height: height), angle: edgeAngle(quad)), at: quad[2])
        ]
    }

    private func edgeAngle(_ quad: [CGPoint]) -> Double {
        let edge = quad[1] - quad[0]
        return atan2(edge.y, edge.x)
    }

    private func scale(_ drag: Drag, index: Int, delta: CGPoint, modifiers: ToolModifiers) -> [CGPoint] {
        guard let map = ImageMapping(source: source, quad: drag.quad) else { return drag.quad }
        let rect = source.cgRect
        let corners = rect.corners
        let handles = BoxHandles.points(corners)
        let start = handles[index]
        let anchor = modifiers.contains(.option) ? rect.midpoint : handles[(index + 4) % 8]
        let handleOnQuad = BoxHandles.points(drag.quad)[index]
        let target = handleOnQuad + delta
        let a = map.sourcePoint(handleOnQuad.x, handleOnQuad.y)
        let b = map.sourcePoint(target.x, target.y)
        let p = start + CGPoint(x: b.x - a.x, y: b.y - a.y)
        let corner = index.isMultiple(of: 2)
        let moveX = corner || index == 3 || index == 7
        let moveY = corner || index == 1 || index == 5
        var sx = moveX ? (p.x - anchor.x) / (start.x - anchor.x) : 1
        var sy = moveY ? (p.y - anchor.y) / (start.y - anchor.y) : 1
        if corner != modifiers.contains(.shift) {
            if corner {
                let magnitude = abs(sx - 1) >= abs(sy - 1) ? abs(sx) : abs(sy)
                sx = sx < 0 ? -magnitude : magnitude
                sy = sy < 0 ? -magnitude : magnitude
            } else if moveX {
                sy = abs(sx)
            } else {
                sx = abs(sy)
            }
        }
        // Handles can cross the opposite edge, but the exact zero-scale position is singular.
        if abs(sx) < 0.001 || abs(sy) < 0.001 { return drag.quad }
        return corners.map { map.point(CGPoint(x: anchor.x + ($0.x - anchor.x) * sx,
                                              y: anchor.y + ($0.y - anchor.y) * sy)) }
    }

    private func skewEdge(of index: Int, on quad: [CGPoint], delta: CGPoint) -> Int {
        let corner = index / 2
        let forward = quad[(corner + 1) % 4] - quad[corner]
        let backward = quad[(corner + 3) % 4] - quad[corner]
        let alongForward = abs(delta.x * forward.x + delta.y * forward.y) / forward.length
        let alongBackward = abs(delta.x * backward.x + delta.y * backward.y) / backward.length
        return alongForward >= alongBackward ? (index + 1) % 8 : (index + 7) % 8
    }

    private func distort(_ original: [CGPoint], index: Int, delta: CGPoint, perspective: Bool) -> [CGPoint] {
        var out = original
        let corner = index / 2
        let next = (corner + 1) % 4
        if !index.isMultiple(of: 2) {
            let edge = original[next] - original[corner]
            let unit = edge * (1 / max(edge.length, 0.001))
            let skew = unit * (delta.x * unit.x + delta.y * unit.y)
            out[corner] = out[corner] + skew
            out[next] = out[next] + skew
        } else if isVector {
            out[corner] = out[corner] + delta
            out[next] = out[next] + delta
        } else if perspective {
            // Move the two corners of the nearer edge symmetrically, along that edge.
            let side = abs(delta.x) >= abs(delta.y) ? corner ^ 1 : corner ^ 3
            let edge = original[corner] - original[side]
            let unit = edge * (1 / max(edge.length, 0.001))
            let amount = delta.x * unit.x + delta.y * unit.y
            out[corner] = out[corner] + unit * amount
            out[side] = out[side] - unit * amount
        } else {
            out[corner] = out[corner] + delta
        }
        return out
    }
}
