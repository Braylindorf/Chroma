import ChromaCore
import CoreGraphics

@MainActor
final class StripMarqueeTool: QueuedSelectionTool {
    let id: ToolID
    private struct Gesture {
        let size: IntSize
        let mode: SelectionMode
        let feather: Double
        var rect: IntRect?
    }
    private let edits: SelectionEditQueue<IntRect>
    private var gesture: Gesture?

    init(id: ToolID) {
        self.id = id
        edits = SelectionEditQueue(name: id.displayName)
    }

    var hasPendingState: Bool { hasLiveSelection || hasReleasedSelection }
    var hasLiveSelection: Bool { gesture != nil }
    var hasReleasedSelection: Bool { edits.isRunning }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        edits.beginGesture(in: ctx)
        let options = (e.input?.options ?? ctx.options).selection
        gesture = Gesture(size: ctx.document.size,
                          mode: SelectionMode(starting: e.modifiers, fallback: options.mode),
                          feather: options.feather, rect: strip(at: e.location, in: ctx.document.size))
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let gesture else { return }
        let rect = strip(at: e.location, in: gesture.size)
        guard rect != gesture.rect else { return }
        self.gesture?.rect = rect
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard gesture != nil else { return }
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let rect = gesture?.rect ?? edits.preview else { return [] }
        return [.rect(rect.cgRect, .dashed)]
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let gesture else { cancelPending(ctx); return }
        self.gesture = nil
        guard edits.matches(ctx), let rect = gesture.rect else {
            ctx.invalidateOverlay()
            return
        }
        let size = gesture.size
        let feather = gesture.feather
        let mode = gesture.mode
        let small = size.area <= 65_536 && feather <= 16
        edits.submit(.init(preview: rect, canRunInline: small) { base in
            try Task.checkCancellation()
            let mask = SelectionOps.rectangle(rect.cgRect, canvas: size, antiAlias: false, feather: feather)
            return .comparing(SelectionGesture.combine(mask, with: base, mode: mode), with: base)
        }, in: ctx)
    }

    /// A strip still under the pointer is abandoned; released strips finish before the switch or command.
    func deactivate(_ ctx: any ToolContext) { finishReleased(ctx) }
    func resolvePendingBeforeCommand(removing _: Set<LayerID>, _ ctx: any ToolContext) { finishReleased(ctx) }

    private func finishReleased(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        gesture = nil
        edits.finish(in: ctx)
        ctx.invalidateOverlay()
    }

    /// Escape cancels the gesture under the pointer and any work still building.
    func keyDown(_ key: ToolKey, modifiers _: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        gesture = nil
        edits.cancel()
        ctx.invalidateOverlay()
    }

    private func strip(at point: CGPoint, in size: IntSize) -> IntRect? {
        let row = id == .singleRowMarquee
        let position = row ? point.y : point.x
        let limit = row ? size.height : size.width
        guard !size.isEmpty, position.isFinite, 0 <= position, position < Double(limit) else { return nil }
        return row ? IntRect(x: 0, y: Int(position), width: size.width, height: 1)
            : IntRect(x: Int(position), y: 0, width: 1, height: size.height)
    }
}
