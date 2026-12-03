import ChromaCore
import CoreGraphics

@MainActor
final class MarqueeTool: Tool, SnapFeedbackProviding {
    let id: ToolID
    private struct Gesture {
        var origin: CGPoint
        var end: CGPoint
        var last: CGPoint
        var dragged = false
        let input: CanvasGestureInput?
        var options: SelectionOptions
        var mode: SelectionMode
        var modifiers: ToolModifiers = []
        /// Keys that chose how to combine and are still down. They shape nothing until they are pressed again.
        var combining: ToolModifiers = []
        var snapper: Snapper?
        var feedback: SnapFeedback?

        mutating func hold(_ modifiers: ToolModifiers) {
            combining.formIntersection(modifiers)
            self.modifiers = modifiers.subtracting(combining)
        }

        var hasShape: Bool { dragged || options.marqueeStyle == .fixedSize }
    }
    private var gesture: Gesture?
    var snapFeedback: SnapFeedback? { gesture?.feedback }

    init(id: ToolID) { self.id = id }

    var hasPendingState: Bool { gesture != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let options = (e.input?.options ?? ctx.options).selection
        let snapper = e.input.map { $0.snapper } ?? ctx.makeSnapper()
        let origin = e.modifiers.disablesSnapping ? e.location : snapper?.snap(e.location, zoom: e.input?.zoom ?? ctx.viewport.zoom) ?? e.location
        // With nothing selected there is nothing to combine with, and the keys shape the marquee from the start.
        let combines = (e.input.map { $0.selection } ?? ctx.document.selection) != nil
        gesture = Gesture(origin: origin, end: origin, last: e.location, input: e.input, options: options,
                          mode: combines ? SelectionMode(starting: e.modifiers, fallback: options.mode) : options.mode,
                          modifiers: combines ? [] : e.modifiers,
                          combining: combines ? e.modifiers.intersection([.shift, .option]) : [], snapper: snapper)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var state = gesture else { return }
        if !state.dragged, e.location == state.last { return }
        state.dragged = true
        // Canvas hosts may forward Space in the event. The physical key state also covers
        // AppKit hosts that only propagate the standard NSEvent modifier flags.
        let space = e.modifiers.contains(.space)
            || (e.input == nil && e.timestamp > 0 && CGEventSource.keyState(.combinedSessionState, key: 49))
        if space {
            let delta = e.location - state.last
            state.origin = state.origin + delta
            state.end = state.end + delta
        } else {
            state.end = e.location
            if let snapper = state.snapper, !e.modifiers.disablesSnapping {
                state.end = snapper.snap(e.location, zoom: e.input?.zoom ?? ctx.viewport.zoom)
            }
            state.feedback = state.snapper?.feedback(forPoint: state.end)
            state.hold(e.modifiers)
        }
        state.last = e.location
        gesture = state
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard var state = gesture, !modifiers.contains(.space) else { return }
        if state.dragged {
            state.hold(modifiers)
        } else {
            state.combining.formIntersection(modifiers)
        }
        gesture = state
        ctx.invalidateOverlay()
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let state = gesture, state.hasShape else { return [] }
        let rect = rectangle(state)
        let shape: OverlayItem = id == .ellipticalMarquee
            ? .path(CGPath(ellipseIn: rect, transform: nil), .dashed) : .rect(rect, .dashed)
        return [shape, .label(geometryLabel(rect.size), at: state.end)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let state = gesture else { return }
        gesture = nil
        defer { ctx.invalidateOverlay() }
        guard state.hasShape else {
            if state.mode == .replace { SelectionGesture.finish(nil, in: ctx, name: id.displayName) }
            return
        }
        let make = id == .ellipticalMarquee ? SelectionOps.ellipse : SelectionOps.rectangle
        let mask = make(rectangle(state), ctx.document.size, state.options.antiAlias, state.options.feather)
        let combined = SelectionGesture.combine(mask, with: state.input.map { $0.selection } ?? ctx.document.selection, mode: state.mode)
        SelectionGesture.finish(combined, in: ctx, name: id.displayName)
    }

    func cancelPending(_ ctx: any ToolContext) {
        gesture = nil
        ctx.invalidateOverlay()
    }

    private func rectangle(_ state: Gesture) -> CGRect {
        let delta = state.end - state.origin
        let centered = state.modifiers.contains(.option)
        let options = state.options
        let fixedWidth = options.fixedWidth.isFinite ? clamp(options.fixedWidth, 0.01, 1e7) : 1
        let fixedHeight = options.fixedHeight.isFinite ? clamp(options.fixedHeight, 0.01, 1e7) : 1
        var w = abs(delta.x), h = abs(delta.y)
        if options.marqueeStyle == .fixedSize {
            w = fixedWidth
            h = fixedHeight
        } else {
            let ratio: Double? = state.modifiers.contains(.shift) ? 1
                : options.marqueeStyle == .fixedRatio ? fixedWidth / fixedHeight : nil
            if let ratio {
                w = max(w, h * ratio)
                h = w / ratio
            }
            if centered { w *= 2; h *= 2 }
        }
        let x = state.origin.x - (centered ? w / 2 : delta.x < 0 ? w : 0)
        let y = state.origin.y - (centered ? h / 2 : delta.y < 0 ? h : 0)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
