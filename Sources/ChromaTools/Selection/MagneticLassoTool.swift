import ChromaCore
import CoreGraphics

@MainActor
final class MagneticLassoTool: QueuedSelectionTool {
    let id: ToolID = .magneticLasso
    private let trace = MagneticTraceGesture()
    private let edits = SelectionEditQueue<CGPath>(name: ToolID.magneticLasso.displayName)
    private var options = SelectionOptions()
    private var mode = SelectionMode.replace
    private var size = IntSize.zero

    var hasPendingState: Bool { hasLiveSelection || hasReleasedSelection }
    var hasLiveSelection: Bool { trace.isActive }
    var hasReleasedSelection: Bool { edits.isRunning }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if trace.isActive, !edits.matches(ctx) { cancelPending(ctx) }
        if trace.isActive {
            if trace.click(event, ctx) { commitPending(ctx) }
        } else {
            guard ctx.document.bounds.contains(event.pixel) else { return }
            ctx.finishReleasedPaint()
            edits.finish(in: ctx)
            let options = (event.input?.options ?? ctx.options).selection
            guard trace.begin(event, width: options.magneticWidth, contrast: options.magneticContrast,
                              frequency: options.magneticFrequency, ctx) else { return }
            edits.beginGesture(in: ctx)
            self.options = options
            mode = SelectionMode(starting: event.modifiers, fallback: options.mode)
            size = ctx.document.size
            ctx.invalidateOverlay()
        }
    }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard trace.isActive else { return }
        guard edits.matches(ctx) else { cancelPending(ctx); return }
        trace.mouseMoved(event, ctx)
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard trace.isActive else { return }
        guard edits.matches(ctx) else { cancelPending(ctx); return }
        trace.mouseDragged(event, ctx)
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) { trace.mouseUp(event, ctx) }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard trace.isActive else { return }
        guard edits.matches(ctx) else { cancelPending(ctx); return }
        trace.modifiersChanged(modifiers, ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        if trace.isActive { return trace.overlay() }
        return edits.preview.map { [.path($0, .dashed)] } ?? []
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .return: commitPending(ctx)
        case .escape: cancelPending(ctx)
        case .delete where trace.isActive: trace.deleteAnchor(ctx)
        default: return false
        }
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        guard trace.isActive else { edits.finish(in: ctx); return }
        let points = trace.takePoints(ctx)
        let size = size, options = options, mode = mode
        defer { ctx.invalidateOverlay() }
        guard points.count >= 3, edits.matches(ctx) else { return }
        edits.submit(.init(preview: closedPath(points), canRunInline: size.area <= 65_536 && options.feather <= 16) { base in
            try Task.checkCancellation()
            let mask = SelectionOps.polygon(points, canvas: size, antiAlias: options.antiAlias, feather: options.feather)
            return .comparing(SelectionGesture.combine(mask, with: base, mode: mode), with: base)
        }, in: ctx)
    }

    func deactivate(_ ctx: any ToolContext) { finishReleased(ctx) }
    func resolvePendingBeforeCommand(removing _: Set<LayerID>, _ ctx: any ToolContext) { finishReleased(ctx) }

    func cancelPending(_ ctx: any ToolContext) {
        trace.reset()
        edits.cancel()
        ctx.invalidateOverlay()
    }

    private func finishReleased(_ ctx: any ToolContext) {
        trace.reset()
        edits.finish(in: ctx)
        ctx.invalidateOverlay()
    }
}
