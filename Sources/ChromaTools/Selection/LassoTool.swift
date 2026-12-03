import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class LassoTool: Tool {
    let id: ToolID
    private var points: [CGPoint] = []
    private var pointer: CGPoint?
    private var input: CanvasGestureInput?
    private var options = SelectionOptions()
    private var mode = SelectionMode.replace
    private var drawing = false
    private var polygon = false
    private var segment = false

    init(id: ToolID) { self.id = id }

    var hasPendingState: Bool { !points.isEmpty }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if points.isEmpty {
            input = e.input
            options = (input?.options ?? ctx.options).selection
            mode = SelectionMode(starting: e.modifiers, fallback: options.mode)
            points = [e.location]
            pointer = e.location
            polygon = id == .polygonalLasso
            drawing = !polygon
        } else if polygon, let first = points.first {
            let closes = points.count >= 3 && first.distance(to: e.location) * (e.input?.zoom ?? ctx.viewport.zoom) <= 7
            if closes {
                commitPending(ctx)
                return
            }
            let endpoint = constrained(e.location, with: e.modifiers)
            append(endpoint, minimumDistance: 0.1)
            pointer = endpoint
            if e.clickCount > 1 { commitPending(ctx) }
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
            commitPending(ctx)
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard !points.isEmpty else { return [] }
        let path = CGMutablePath()
        path.addLines(between: points)
        if let pointer { path.addLine(to: pointer) }
        return [.path(path, .dashed)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .return: commitPending(ctx)
        case .escape: cancelPending(ctx)
        case .delete where polygon:
            points.removeLast()
            if points.isEmpty { reset() }
            ctx.invalidateOverlay()
        default: return false
        }
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        let selectionAtStart = input.map { $0.selection } ?? ctx.document.selection
        let polygonPoints = points
        reset()
        defer { ctx.invalidateOverlay() }
        if polygonPoints.count >= 3 {
            let incoming = SelectionOps.polygon(polygonPoints, canvas: ctx.document.size, antiAlias: options.antiAlias,
                                                feather: options.feather)
            let selection = SelectionGesture.combine(incoming, with: selectionAtStart, mode: mode)
            SelectionGesture.finish(selection, in: ctx, name: id.displayName)
        } else if polygonPoints.count == 1, id == .lasso, mode == .replace {
            SelectionGesture.finish(nil, in: ctx, name: id.displayName)
        }
    }

    func cancelPending(_ ctx: any ToolContext) {
        reset()
        ctx.invalidateOverlay()
    }

    private func reset() {
        input = nil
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
