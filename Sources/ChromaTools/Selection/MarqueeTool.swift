import ChromaCore
import CoreGraphics

@MainActor
final class MarqueeTool: QueuedSelectionTool, SnapFeedbackProviding {
    let id: ToolID
    private struct Gesture {
        var origin: CGPoint
        var end: CGPoint
        var last: CGPoint
        var dragged = false
        var options: SelectionOptions
        var mode: SelectionMode
        var modifiers: ToolModifiers = []
        var combinedModifiers: ToolModifiers = []
        /// Keys that chose how to combine and are still down. They shape nothing until they are pressed again.
        var combining: ToolModifiers = []
        var snapper: Snapper?
        var feedback: SnapFeedback?

        mutating func hold(_ modifiers: ToolModifiers) {
            combining.formIntersection(modifiers)
            self.modifiers = modifiers
            combinedModifiers = modifiers.subtracting(combining)
        }

        var hasShape: Bool { dragged || options.marqueeStyle == .fixedSize }
    }
    private let edits: SelectionEditQueue<CGRect>
    private var gesture: Gesture?
    var snapFeedback: SnapFeedback? { gesture?.feedback }

    init(id: ToolID) {
        self.id = id
        edits = SelectionEditQueue(name: id.displayName)
    }

    var hasPendingState: Bool { hasLiveSelection || hasReleasedSelection }
    var hasLiveSelection: Bool { gesture != nil }
    var hasReleasedSelection: Bool { edits.isRunning }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let options = (e.input?.options ?? ctx.options).selection
        let snapper = e.input.map { $0.snapper } ?? ctx.makeSnapper()
        let origin = e.modifiers.disablesSnapping ? e.location : snapper?.snap(e.location, zoom: e.input?.zoom ?? ctx.viewport.zoom) ?? e.location
        gesture = Gesture(origin: origin, end: origin, last: e.location, options: options,
                          mode: SelectionMode(starting: e.modifiers, fallback: options.mode), modifiers: e.modifiers,
                          combining: e.modifiers.intersection([.shift, .option]), snapper: snapper)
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
        release(ctx)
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

    private func combinesWithSelection(_ ctx: any ToolContext) -> Bool {
        if let preview = edits.preview { return !preview.isNull }
        return ctx.document.selection != nil
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        let rect: CGRect
        if let state = gesture, state.hasShape {
            rect = rectangle(state, combining: combinesWithSelection(ctx))
        } else if let preview = edits.preview, !preview.isNull {
            rect = preview
        } else { return [] }
        let shape: OverlayItem = id == .ellipticalMarquee
            ? .path(CGPath(ellipseIn: rect, transform: nil), .dashed) : .rect(rect, .dashed)
        guard let state = gesture, state.hasShape else { return [shape] }
        return [shape, .label(geometryLabel(rect.size), at: state.end)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        if hasLiveSelection { gesture = nil } else { edits.cancelLatest() }
        ctx.invalidateOverlay()
        return true
    }

    private func release(_ ctx: any ToolContext) {
        guard let state = gesture else { return }
        gesture = nil
        defer { ctx.invalidateOverlay() }
        let options = state.options, mode = state.mode
        guard state.hasShape else {
            if mode == .replace { edits.submitShape(.null, click: true, feather: 0, in: ctx) { _ in nil } }
            return
        }
        // Only the preceding edit knows whether Shift and Option combine or shape this rectangle.
        let first = rectangle(state, combining: false), combined = rectangle(state, combining: true)
        let preview = combinesWithSelection(ctx) ? combined : first
        let size = ctx.document.size, ellipse = id == .ellipticalMarquee
        edits.submitShape(preview, click: false, feather: options.feather, in: ctx) { base in
            let make = ellipse ? SelectionOps.ellipse : SelectionOps.rectangle
            let mask = make(base == nil ? first : combined, size, options.antiAlias, options.feather)
            return SelectionGesture.combine(mask, with: base, mode: base == nil ? options.mode : mode)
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
        gesture = nil
        edits.cancel()
        ctx.invalidateOverlay()
    }

    private func rectangle(_ state: Gesture, combining: Bool) -> CGRect {
        let modifiers = combining ? state.combinedModifiers : state.modifiers
        let delta = state.end - state.origin
        let centered = modifiers.contains(.option)
        let options = state.options
        let fixedWidth = options.fixedWidth.isFinite ? clamp(options.fixedWidth, 0.01, 1e7) : 1
        let fixedHeight = options.fixedHeight.isFinite ? clamp(options.fixedHeight, 0.01, 1e7) : 1
        var w = abs(delta.x), h = abs(delta.y)
        if options.marqueeStyle == .fixedSize {
            w = fixedWidth
            h = fixedHeight
        } else {
            let ratio: Double? = modifiers.contains(.shift) ? 1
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
