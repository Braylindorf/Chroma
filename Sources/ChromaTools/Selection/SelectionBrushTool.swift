import ChromaCore
import CoreGraphics

@MainActor
final class SelectionBrushTool: QueuedSelectionTool {
    let id: ToolID = .selectionBrush
    private let edits = SelectionEditQueue<SelectionBrushStroke>(name: ToolID.selectionBrush.displayName)
    private var stroke: SelectionBrushStroke?

    var hasPendingState: Bool { hasLiveSelection || hasReleasedSelection }
    var hasLiveSelection: Bool { stroke != nil }
    var hasReleasedSelection: Bool { edits.isRunning }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        .brush(diameter: stroke?.diameter ?? Self.diameter(ctx.options.selection.selectionBrushDiameter))
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard e.location.x.isFinite, e.location.y.isFinite else { return }
        edits.beginGesture(in: ctx)
        let options = (e.input?.options ?? ctx.options).selection
        stroke = SelectionBrushStroke(points: [e.location], diameter: Self.diameter(options.selectionBrushDiameter),
                                      hardness: options.selectionBrushHardness,
                                      mode: Self.mode(setting: options.selectionBrushMode, held: e.modifiers))
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let last = stroke?.points.last, last != e.location, e.location.x.isFinite, e.location.y.isFinite else { return }
        stroke?.points.append(e.location)
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard stroke != nil else { return }
        mouseDragged(e, ctx)
        releaseStroke(ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let preview = stroke ?? edits.preview else { return [] }
        // The tint is about the pixels under the brush. New and Intersect show the adding color, because those
        // pixels are the ones that can end up selected. Only Subtract takes them out.
        return [.selectionStroke(points: Array(preview.points.suffix(128)), diameter: preview.diameter,
                                 subtracting: preview.mode == .subtract)]
    }

    func commitPending(_ ctx: any ToolContext) {
        if stroke != nil { releaseStroke(ctx) }
        else { cancelPending(ctx) }
    }

    /// A stroke still under the pointer is abandoned; released strokes finish before the switch or command.
    func deactivate(_ ctx: any ToolContext) { finishReleased(ctx) }
    func resolvePendingBeforeCommand(removing _: Set<LayerID>, _ ctx: any ToolContext) { finishReleased(ctx) }

    private func finishReleased(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        stroke = nil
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
        edits.cancel()
        stroke = nil
        ctx.invalidateOverlay()
    }

    private func releaseStroke(_ ctx: any ToolContext) {
        guard edits.matches(ctx) else { cancelPending(ctx); return }
        guard let stroke else { return }
        self.stroke = nil
        let size = ctx.document.size
        let small = size.area <= 65_536 && stroke.points.count <= 8 && stroke.diameter <= 64
        edits.submit(.init(preview: stroke, canRunInline: small) { try stroke.apply(to: $0, size: size) }, in: ctx)
    }

    /// The rule of the other selection tools, except that Option alone flips Subtract to Add.
    private static func mode(setting: SelectionMode, held: ToolModifiers) -> SelectionMode {
        if setting == .subtract, held.contains(.option), !held.contains(.shift) { return .add }
        return SelectionMode(starting: held, fallback: setting)
    }

    private static func diameter(_ value: Double) -> Double { value.isFinite ? clamp(value, 1, 5000) : 20 }
}
