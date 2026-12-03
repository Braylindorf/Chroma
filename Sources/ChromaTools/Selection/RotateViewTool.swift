import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class RotateViewTool: Tool {
    let id: ToolID = .rotateView

    private struct Drag {
        let center: CGPoint
        let initialRotation: Double
        var rawRotation: Double
        var lastAngle: Double?
        var pointer: CGPoint
        var hasTurned = false
    }

    private var drag: Drag?
    var hasPendingState: Bool { drag != nil }

    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let center = CGPoint(x: ctx.viewSize.width / 2, y: ctx.viewSize.height / 2)
        let rotation = ctx.viewport.rotation
        drag = Drag(center: center, initialRotation: rotation, rawRotation: rotation,
                    lastAngle: pointerAngle(e.viewLocation, around: center), pointer: e.viewLocation)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var drag else { return }
        let angle = pointerAngle(e.viewLocation, around: drag.center)
        if let previous = drag.lastAngle, let angle {
            // Small signed steps keep the sweep continuous across the atan2 boundary.
            let delta = (angle - previous).remainder(dividingBy: 2 * .pi)
            drag.rawRotation += delta
            drag.hasTurned = drag.hasTurned || delta != 0
        }
        drag.lastAngle = angle
        drag.pointer = e.viewLocation
        self.drag = drag
        if drag.hasTurned, angle != nil { apply(drag.rawRotation, modifiers: e.modifiers, in: ctx) }
        ctx.invalidateOverlay()
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard let drag, drag.hasTurned, drag.lastAngle != nil else { return }
        apply(drag.rawRotation, modifiers: modifiers, in: ctx)
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let drag else { return }
        self.drag = nil
        if drag.hasTurned { setRotation(ctx.viewport.normalizedRotation, in: ctx) }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let drag else { return }
        self.drag = nil
        setRotation(drag.initialRotation, in: ctx)
        ctx.invalidateOverlay()
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let drag else { return [] }
        let viewport = ctx.viewport
        let text = String(format: "%.1f°", viewport.rotationDegrees)
        return [.label(text, at: viewport.viewToDocument(drag.pointer, viewSize: ctx.viewSize))]
    }

    private func pointerAngle(_ point: CGPoint, around center: CGPoint) -> Double? {
        let dx = point.x - center.x, dy = point.y - center.y
        // Inside 6 points the pointer gives no stable direction. The first sample outside re-anchors.
        guard dx * dx + dy * dy >= 36 else { return nil }
        return atan2(dy, dx)
    }

    private func apply(_ angle: Double, modifiers: ToolModifiers, in ctx: any ToolContext) {
        let step = Double.pi / 12
        setRotation(modifiers.contains(.shift) ? (angle / step).rounded() * step : angle, in: ctx)
    }

    private func setRotation(_ angle: Double, in ctx: any ToolContext) {
        // A rotation about the view center only changes the angle, even in a panned view.
        if angle != ctx.viewport.rotation { ctx.viewport.rotation = angle }
    }
}
