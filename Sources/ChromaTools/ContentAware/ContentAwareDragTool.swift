import ChromaCore
import CoreGraphics

/// Patch and Content-Aware Move share lasso and drop geometry. All rasterizing, lifting and
/// blending happens after release on the area worker.
@MainActor
final class ContentAwareDragTool: ContentAwareTool {
    private struct Lasso: Sendable {
        var points: [CGPoint]
        var bounds: CGRect
        let base: Selection?
        let mode: SelectionMode

        mutating func append(_ p: CGPoint) {
            guard points.last != p else { return }
            points.append(p)
            bounds = bounds.union(CGRect(origin: p, size: .zero))
        }

        func selection(canvas: IntSize) throws -> Selection? {
            let rect = bounds.intersection(CGRect(origin: .zero, size: canvas.cgSize))
            guard points.count >= 3, !rect.isNull, !rect.isEmpty else { return nil }
            try ContentAwareMask.checkSize(IntRect(enclosing: rect))
            let polygon = SelectionOps.polygon(points, canvas: canvas)
            return SelectionGesture.combine(polygon, with: base, mode: mode)
        }
    }

    private enum Area: Sendable {
        case selection(Selection), lasso(Lasso)
        var bounds: IntRect {
            switch self {
            case .selection(let value): value.bounds ?? .zero
            case .lasso(let value): IntRect(enclosing: value.bounds)
            }
        }
        func selection(canvas: IntSize) throws -> Selection? {
            switch self {
            case .selection(let value): value
            case .lasso(let value): try value.selection(canvas: canvas)
            }
        }
    }

    private struct Drag {
        let layerID: LayerID
        let from: IntPoint
        let area: Area
        var delta = IntPoint.zero
    }

    private struct Transform {
        let drag: Drag
        let source: IntRect
        var quad: [CGPoint]
        var gesture: AffineBoxDrag?
    }

    private var lasso: Lasso?
    private var draft: Lasso?
    private var drag: Drag?
    private var transform: Transform?
    private var revision: UInt64 = 0
    private var options = ContentAwareOptions()

    override var hasPendingState: Bool { super.hasPendingState || lasso != nil || draft != nil || drag != nil || transform != nil }

    override func cursor(_ ctx: any ToolContext) -> ToolCursor {
        drag == nil ? .crosshair : .move
    }

    override func cursor(at point: CGPoint, _ ctx: any ToolContext) -> ToolCursor {
        guard let transform, revision == ctx.documentRevision else { return cursor(ctx) }
        let handle = transform.gesture?.handle ?? AffineBoxDrag.hit(point, quad: transform.quad, in: ctx.viewport)
        switch handle {
        case .move: return transform.gesture == nil ? .hand : .closedHand
        case .rotate: return .rotate
        case .scale(let index):
            switch AffineBoxDrag.resizeDirection(index, quad: transform.quad, in: ctx.viewport) {
            case 0: return .resizeHorizontal
            case 1: return .resizeDownRight
            case 2: return .resizeVertical
            default: return .resizeUpRight
            }
        }
    }

    override func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        guard !isFilling, let p = point(e, ctx), ctx.allowsNewSelection() else { return }
        if revision != ctx.documentRevision { clearGeometry(ctx) }
        revision = ctx.documentRevision
        if var transform {
            let handle = AffineBoxDrag.hit(p, quad: transform.quad, in: ctx.viewport)
            transform.gesture = AffineBoxDrag(start: p, quad: transform.quad, handle: handle)
            self.transform = transform
            return
        }
        options = ctx.options.contentAware
        guard let edit = edit(ctx, sampleAllLayers: false) else { return }
        if id == .contentAwareMove {
            if edit.destination.isMask { ctx.showMessage("Content-Aware Move requires a pixel target."); return }
            guard let active = ctx.document.activeLayer, !active.locks.contains(.position),
                  !active.locks.contains(.transparency) else {
                ctx.showMessage("Unlock layer position and transparency to move the selection.")
                return
            }
        }
        let selection = ctx.document.selection
        let modifies = e.modifiers.contains(.shift) || e.modifiers.contains(.option)
        let area: Area?
        if let draft, draft.bounds.contains(p), !modifies {
            area = .lasso(draft)
        } else if let selection, selection.coverage(p.intPoint.x, p.intPoint.y) > 0, !modifies {
            area = .selection(selection)
        } else {
            area = nil
        }
        if let area {
            drag = Drag(layerID: edit.destination.id, from: p.intPoint, area: area)
        } else {
            let mode = SelectionMode(starting: e.modifiers, fallback: .replace)
            lasso = Lasso(points: [p], bounds: CGRect(origin: p, size: .zero), base: selection, mode: mode)
        }
        ctx.invalidateOverlay()
    }

    override func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard revision == ctx.documentRevision, let p = point(e, ctx) else { return }
        if let transform, let gesture = transform.gesture {
            self.transform?.gesture?.lastPoint = p
            self.transform?.quad = gesture.update(to: p, source: transform.source, modifiers: e.modifiers)
        } else if let start = drag?.from {
            var delta = p.intPoint - start
            if e.modifiers.contains(.shift) {
                if abs(delta.x) > abs(delta.y) { delta.y = 0 } else { delta.x = 0 }
            }
            drag?.delta = delta
        } else if lasso != nil {
            lasso?.append(p)
        } else {
            return
        }
        ctx.invalidateOverlay()
    }

    override func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard let point = transform?.gesture?.lastPoint else { return }
        mouseDragged(ToolEvent(location: point, modifiers: modifiers), ctx)
    }

    override func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard revision == ctx.documentRevision else { clearGeometry(ctx); return }
        mouseDragged(e, ctx)
        if transform != nil {
            transform?.gesture = nil
        } else if let lasso {
            if lasso.points.count >= 3, !lasso.bounds.isEmpty { draft = lasso }
            self.lasso = nil
        } else if let drag {
            self.drag = nil
            if drag.delta != .zero {
                if id == .contentAwareMove, options.transformOnDrop {
                    let source = drag.area.bounds.intersection(ctx.document.bounds)
                    guard !source.isEmpty else {
                        clearGeometry(ctx)
                        ctx.showMessage(ContentAwareError.empty.localizedDescription)
                        return
                    }
                    let quad = source.offset(by: drag.delta).cgRect.corners
                    transform = Transform(drag: drag, source: source, quad: quad)
                    ctx.showMessage("Move, resize, or rotate the drop. Press Return to apply or Escape to cancel.")
                } else {
                    apply(drag, transformsTo: nil, ctx)
                }
            }
        }
        ctx.invalidateOverlay()
    }

    override func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard revision == ctx.documentRevision else { return [] }
        if let transform {
            let handles = AffineBoxDrag.handles(for: transform.quad, in: ctx.viewport)
            return [
                .path(closedPath(transform.quad), .solid),
                .line(from: handles.scale[1], to: handles.rotate, .solid),
                .handles(handles.scale + [handles.rotate])
            ]
        }
        if let drag { return [.rect(drag.area.bounds.offset(by: drag.delta).cgRect, .dashed)] }
        if let lasso = lasso ?? draft, lasso.points.count > 1 {
            let path = CGMutablePath()
            let sample = max(1, (lasso.points.count + 255) / 256)
            let points = stride(from: 0, to: lasso.points.count, by: sample).map { lasso.points[$0] }
            path.addLines(between: points)
            if let end = lasso.points.last { path.addLine(to: end) }
            path.closeSubpath()
            return [.path(path, .dashed)]
        }
        return []
    }

    override func commitPending(_ ctx: any ToolContext) {
        if transform != nil {
            applyTransform(ctx)
        } else {
            clearGeometry(ctx)
            super.commitPending(ctx)
        }
    }

    private func applyTransform(_ ctx: any ToolContext) {
        guard let transform else { return }
        guard revision == ctx.documentRevision, transform.drag.layerID == ctx.document.activeLayerID else {
            clearGeometry(ctx)
            return
        }
        do {
            guard let mapping = ImageMapping(source: transform.source, quad: transform.quad) else {
                throw ContentAwareError.dropTooSmall
            }
            try ContentAwareMask.checkSize(transform.source)
            _ = try ContentAwarePlacement.bounds(of: transform.source, mapping: mapping, canvas: ctx.document.bounds)
            clearGeometry(ctx)
            if mapping.integerTranslation != .zero { apply(transform.drag, transformsTo: mapping, ctx) }
        } catch {
            ctx.showMessage(error.localizedDescription)
        }
    }

    override func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        if key == .return, transform != nil {
            commitPending(ctx)
            return true
        }
        return super.keyDown(key, modifiers: modifiers, ctx)
    }

    override func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        if let transform {
            if layers.contains(transform.drag.layerID) { clearGeometry(ctx) }
            else { applyTransform(ctx) }
            // A command must see either the settled drop or the unchanged document.
            clearGeometry(ctx)
        }
        super.resolvePendingBeforeCommand(removing: layers, ctx)
    }

    override func cancelPending(_ ctx: any ToolContext) {
        clearGeometry(ctx)
        super.cancelPending(ctx)
    }

    private func clearGeometry(_ ctx: any ToolContext) {
        let needed = drag != nil || lasso != nil || draft != nil || transform != nil
        drag = nil
        lasso = nil
        draft = nil
        transform = nil
        if needed { ctx.invalidateOverlay() }
    }

    private func apply(_ drag: Drag, transformsTo mapping: ImageMapping?, _ ctx: any ToolContext) {
        guard revision == ctx.documentRevision, drag.layerID == ctx.document.activeLayerID else { return }
        let tool = id
        let sampleAll = tool == .patch ? options.patchSampleAllLayers : options.moveSampleAllLayers
        guard let current = edit(ctx, sampleAllLayers: sampleAll) else { return }
        let edit = ContentAwareEdit(destination: current.destination, sample: current.sample, options: options,
                                    mode: current.mode)
        draft = nil
        start(edit, named: id.displayName, ctx) { cancellation in
            let canvas = edit.destination.bounds
            guard let selection = try drag.area.selection(canvas: canvas.size),
                  let source = try ContentAwareMask(selection, canvas: canvas) else {
                throw ContentAwareError.empty
            }
            try cancellation.check()
            let moved = source.rect.offset(by: drag.delta)
            if tool == .contentAwareMove {
                let placement = mapping ?? ImageMapping(CGAffineTransform(translationX: CGFloat(drag.delta.x),
                                                                          y: CGFloat(drag.delta.y)))
                return (.move(source: source, mapping: placement), source)
            } else if edit.options.patchDirection == .source {
                return (.patch(source: drag.delta, selected: selection), source)
            } else {
                let hit = moved.intersection(canvas)
                guard !hit.isEmpty else { throw ContentAwareError.empty }
                let mask = ContentAwareMask(rect: hit, coverage: source.coverage.coverage(in: hit.offset(by: .zero - moved.origin)))
                return (.patch(source: .zero - drag.delta, selected: mask.selection(canvas: canvas.size)), mask)
            }
        }
    }

    private func point(_ e: ToolEvent, _ ctx: any ToolContext) -> CGPoint? {
        let p = e.location
        guard p.x.isFinite, p.y.isFinite else { return nil }
        if transform != nil {
            guard abs(p.x) < 1e9, abs(p.y) < 1e9 else { return nil }
            return p
        }
        let size = ctx.document.size.cgSize
        return CGPoint(x: clamp(p.x, -size.width, 2 * size.width), y: clamp(p.y, -size.height, 2 * size.height))
    }
}
