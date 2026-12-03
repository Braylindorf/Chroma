import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class NavigationTool: Tool {
    let id: ToolID
    private var anchor: CGPoint?
    private var initialViewport: Viewport?
    private var scrubbed = false
    private var modifiers: ToolModifiers = []

    init(id: ToolID) { self.id = id }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        if id == .hand { return anchor == nil ? .hand : .closedHand }
        return modifiers.contains(.option) ? .zoomOut : .zoomIn
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        self.modifiers = modifiers
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        anchor = e.viewLocation
        initialViewport = ctx.viewport
        scrubbed = false
        modifiers = e.modifiers
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let anchor, var viewport = initialViewport else { return }
        let movement = e.viewLocation - anchor
        if id == .hand {
            viewport.pan(by: movement)
        } else if abs(movement.x) >= 2 || scrubbed {
            scrubbed = true
            viewport.zoom(to: viewport.zoom * exp(clamp(Double(movement.x) / 120, -12, 12)), anchor: anchor, viewSize: ctx.viewSize)
        } else {
            return
        }
        ctx.viewport = viewport
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let anchor else { return }
        mouseDragged(e, ctx)
        if id == .zoom, !scrubbed {
            var viewport = ctx.viewport
            viewport.zoom(to: viewport.nextZoomStep(up: !modifiers.contains(.option), backingScale: ctx.canvasBackingScale),
                          anchor: anchor, viewSize: ctx.viewSize)
            ctx.viewport = viewport
            ctx.invalidateOverlay()
        }
        self.anchor = nil
        initialViewport = nil
    }

    func deactivate(_ ctx: any ToolContext) {
        anchor = nil
        initialViewport = nil
    }
}
