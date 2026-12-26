import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class LassoTool: QueuedSelectionTool {
    let id: ToolID
    private var points: [CGPoint] = []
    private var pointer: CGPoint?
    private let edits: SelectionEditQueue<[CGPoint]>
    private var options = SelectionOptions()
    private var mode = SelectionMode.replace
    private var drawing = false
    private var polygon = false
    private var segment = false

    init(id: ToolID) {
        self.id = id
        edits = SelectionEditQueue(name: id.displayName)
    }

    var hasPendingState: Bool { hasLiveSelection || hasReleasedSelection }
    var hasLiveSelection: Bool { !points.isEmpty }
    var hasReleasedSelection: Bool { edits.isRunning }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if points.isEmpty {
            options = (e.input?.options ?? ctx.options).selection
            mode = SelectionMode(starting: e.modifiers, fallback: options.mode)
            points = [e.location]
            pointer = e.location
            polygon = id == .polygonalLasso
            drawing = !polygon
        } else if polygon, let first = points.first {
            let closes = points.count >= 3 && first.distance(to: e.location) * (e.input?.zoom ?? ctx.viewport.zoom) <= 7
            if closes {
                release(ctx)
                return
            }
            let endpoint = constrained(e.location, with: e.modifiers)
            append(endpoint, minimumDistance: 0.1)
            pointer = endpoint
            if e.clickCount > 1 { release(ctx) }
        }
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard drawing else { return }
        let endpoint = constrained(e.location, with: e.modifiers)
        if e.modifiers.contains(.option) {
            segment = true
        } else {
            if segment, let pointer { append(pointer, minimumDistance: 0.1) }
            segment = false
            append(endpoint, minimumDistance: 0.5 / (e.input?.zoom ?? ctx.viewport.zoom))
        }
        pointer = endpoint
        ctx.invalidateOverlay()
    }

    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard polygon, hasPendingState else { return }
        pointer = constrained(e.location, with: e.modifiers)
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard drawing else { return }
        mouseDragged(e, ctx)
        drawing = false
        if segment, let pointer {
            append(pointer, minimumDistance: 0.1)
            segment = false
            polygon = true
            ctx.invalidateOverlay()
        } else {
            release(ctx)
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard hasLiveSelection else {
            guard let preview = edits.preview, preview.count >= 3 else { return [] }
            return [.path(closedPath(preview), .dashed)]
        }
        let path = CGMutablePath()
        path.addLines(between: points)
        if let pointer { path.addLine(to: pointer) }
        return [.path(path, .dashed)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .return where hasLiveSelection: release(ctx)
        case .escape:
            if hasLiveSelection { reset() } else { edits.cancelLatest() }
            ctx.invalidateOverlay()
        case .delete where polygon:
            points.removeLast()
            if points.isEmpty { reset() }
            ctx.invalidateOverlay()
        default: return false
        }
        return true
    }

    private func release(_ ctx: any ToolContext) {
        guard hasLiveSelection else { return }
        let polygonPoints = points, options = options, mode = mode
        reset()
        defer { ctx.invalidateOverlay() }
        if polygonPoints.count >= 3 {
            let size = ctx.document.size
            edits.submitShape(polygonPoints, click: false, feather: options.feather, in: ctx) { base in
                let mask = SelectionOps.polygon(polygonPoints, canvas: size, antiAlias: options.antiAlias, feather: options.feather)
                return SelectionGesture.combine(mask, with: base, mode: mode)
            }
        } else if polygonPoints.count == 1, id == .lasso, mode == .replace {
            edits.submitShape([], click: true, feather: 0, in: ctx) { _ in nil }
        }
    }

    /// History settles released masks before cancelling any gesture still under the pointer.
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if hasReleasedSelection { edits.finish(in: ctx) }
    }

    func commitPending(_ ctx: any ToolContext) {
        release(ctx)
        if hasReleasedSelection { edits.finish(in: ctx) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        reset()
        edits.cancel()
        ctx.invalidateOverlay()
    }

    private func reset() {
        points = []
        pointer = nil
        drawing = false
        polygon = false
        segment = false
    }

    private func constrained(_ point: CGPoint, with modifiers: ToolModifiers) -> CGPoint {
        guard modifiers.contains(.shift), let last = points.last else { return point }
        let delta = point - last
        let angle = (atan2(delta.y, delta.x) / (.pi / 4)).rounded() * (.pi / 4)
        return last + CGPoint(x: cos(angle), y: sin(angle)) * delta.length
    }

    private func append(_ point: CGPoint, minimumDistance: Double) {
        if let last = points.last, last.distance(to: point) < minimumDistance { return }
        points.append(point)
    }
}
