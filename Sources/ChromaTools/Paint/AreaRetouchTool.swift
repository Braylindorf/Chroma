import ChromaCore
import Synchronization

/// Click and box tools that publish a complete edit from a private worker snapshot.
@MainActor
final class AreaRetouchTool: Tool {
    let id: ToolID
    private var pending: Gesture?
    private struct QueuedGesture {
        let down: ToolEvent
        var drag: ToolEvent?
        var up: ToolEvent?
    }
    private var queued: [QueuedGesture] = []

    @MainActor
    private final class Gesture {
        let destination: PaintDestination
        let revision: Int
        let start: IntPoint
        var end: IntPoint
        let render: @Sendable (IntRect, RetouchCancellation) -> AreaPaintResult
        let cancellation = RetouchCancellation()
        var worker: AreaPaintWorker<IntRect, AreaPaintResult>?

        init(destination: PaintDestination, revision: Int, start: IntPoint,
             render: @escaping @Sendable (IntRect, RetouchCancellation) -> AreaPaintResult) {
            self.destination = destination
            self.revision = revision
            self.start = start
            end = start
            self.render = render
        }

        isolated deinit {
            cancellation.cancel()
            worker?.cancel()
        }

        var box: IntRect {
            AreaRetouchTool.box(from: start, to: end)
        }

        var isBox: Bool { max(box.width, box.height) >= 4 }
    }

    init(id: ToolID) { self.id = id }

    var hasPendingState: Bool { pending != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        if pending?.worker != nil {
            queued.append(QueuedGesture(down: event))
            return
        }
        cancelPending(ctx)
        begin(event, ctx)
    }

    private func begin(_ event: ToolEvent, _ ctx: any ToolContext) {
        if let reason = id.unavailableReason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
            ctx.showMessage(reason)
            return
        }
        guard let destination = PaintDestination(ctx, allowsExact16: id == .magicEraser || id == .redEye),
              let layer = ctx.document.activeLayer,
              destination.bounds.contains(event.pixel), !destination.selectionBounds.isEmpty else { return }

        let options = ctx.options.paint
        let render: @Sendable (IntRect, RetouchCancellation) -> AreaPaintResult
        if id == .redEye {
            guard !destination.isMask else {
                ctx.showMessage("Red Eye requires a pixel target.")
                return
            }
            render = { region, cancellation in
                var output = layer
                let dirty = RedEye.correct(region, destination: destination, options: options, layer: &output,
                                           cancellation: cancellation)
                return AreaPaintResult(destination: destination, layer: output, dirty: dirty)
            }
        } else {
            guard !destination.preserveTransparency else {
                ctx.showMessage("Unlock layer transparency to erase.")
                return
            }
            let point = event.pixel
            guard destination.selectionBounds.contains(point),
                  (destination.selection?[point.x, point.y] ?? 255) > 0 else { return }
            let merged = options.magicEraserSampleAllLayers && !destination.isMask
            let exact = merged && ctx.document.exact16BitEditingUnavailableReason != nil
            let exactSource = exact ? ctx.exactCompositeSource() : nil
            if exact && exactSource == nil {
                ctx.showMessage(ctx.document.exactCompositeReason ?? "Exact 16-bit composite sampling is unavailable.")
                return
            }
            let source = merged && !exact ? ctx.retouchCompositeSource() : nil
            render = { _, cancellation in
                var output = layer
                let composite: RasterContent?
                do { composite = try exactSource?(destination.selectionBounds) }
                catch { return AreaPaintResult(destination: destination, layer: output, dirty: nil) }
                let dirty = MagicEraser.erase(from: point, destination: destination, merged: source,
                                              exactComposite: composite, options: options, layer: &output,
                                              cancellation: cancellation)
                return AreaPaintResult(destination: destination, layer: output, dirty: dirty)
            }
        }
        let gesture = Gesture(destination: destination, revision: ctx.structureRevision, start: event.pixel,
                              render: render)
        pending = gesture
        if id == .magicEraser { start(gesture, region: .zero, ctx) }
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard id == .redEye else { return }
        if let index = queued.indices.last, queued[index].up == nil {
            queued[index].drag = event
        } else if let pending, pending.worker == nil {
            pending.end = event.pixel
        }
        ctx.invalidateOverlay()
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard id == .redEye else { return }
        if let index = queued.indices.last, queued[index].up == nil {
            queued[index].up = event
            ctx.invalidateOverlay()
        } else if let pending, pending.worker == nil {
            pending.end = event.pixel
            finishBox(pending, ctx)
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard id == .redEye else { return [] }
        if let last = queued.last, last.up == nil, let drag = last.drag {
            let box = Self.box(from: last.down.pixel, to: drag.pixel)
            return max(box.width, box.height) >= 4 ? [.rect(box.cgRect, .dashed)] : []
        }
        guard let pending, pending.worker == nil, pending.isBox else { return [] }
        return [.rect(pending.box.cgRect, .dashed)]
    }

    private static func box(from start: IntPoint, to end: IntPoint) -> IntRect {
        IntRect(x: min(start.x, end.x), y: min(start.y, end.y),
                width: abs(start.x - end.x) + 1, height: abs(start.y - end.y) + 1)
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    /// Before a command, save or tool switch (`includeInProgress`), a released click is a finished action: like
    /// the Paint Bucket, the command waits for its worker and commits it; only a Red Eye box still being dragged
    /// is dropped. Before undo and redo, a click that has finished commits and one still running is cancelled
    /// (`cancelPending`), so redo keeps the step it would restore.
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        guard includeInProgress else {
            if let pending { publish(pending, ctx) }
            return
        }
        while let gesture = pending, let worker = gesture.worker {
            worker.drain()
            publish(gesture, ctx)
            if pending === gesture { break }   // Cancelled work has no result to publish.
        }
        cancelPending(ctx)
    }

    func deactivate(_ ctx: any ToolContext) { resolvePendingPaint(ctx, includeInProgress: true) }

    func commitPending(_ ctx: any ToolContext) {
        while let pending {
            if pending.worker == nil { finishBox(pending, ctx) }
            pending.worker?.drain()
            publish(pending, ctx)
        }
    }

    func cancelPending(_ ctx: any ToolContext) {
        queued.removeAll()
        guard pending != nil else { return }
        pending = nil
        if id == .redEye { ctx.invalidateOverlay() }
    }

    private func finishBox(_ pending: Gesture, _ ctx: any ToolContext) {
        let region = pending.isBox ? pending.box : IntRect(origin: pending.start, size: IntSize(width: 1, height: 1))
        start(pending, region: region, ctx)
        ctx.invalidateOverlay()
    }

    private func start(_ pending: Gesture, region: IntRect, _ ctx: any ToolContext) {
        let render = pending.render
        let cancellation = pending.cancellation
        if ctx.supportsDeferredBrushCommit {
            let worker = AreaPaintWorker<IntRect, AreaPaintResult>(render: { render($0, cancellation) },
                                                                   notify: { [weak self, weak pending, weak ctx] in
                guard let self, let pending, let ctx else { return }
                self.publish(pending, ctx)
            })
            pending.worker = worker
            worker.submit(region)
        } else {
            apply(render(region, cancellation), from: pending, ctx)
        }
    }

    private func publish(_ gesture: Gesture, _ ctx: any ToolContext) {
        guard pending === gesture, let result = gesture.worker?.takeResult() else { return }
        apply(result, from: gesture, ctx)
    }

    private func apply(_ result: AreaPaintResult, from gesture: Gesture, _ ctx: any ToolContext) {
        pending = nil
        guard gesture.revision == ctx.structureRevision,
              gesture.destination.isCurrent(ctx, revision: gesture.destination.initialRevision) else {
            queued.removeAll()
            return
        }
        defer {
            while pending == nil, !queued.isEmpty {
                let next = queued.removeFirst()
                begin(next.down, ctx)
                if id == .redEye, let pending {
                    pending.end = next.up?.pixel ?? next.drag?.pixel ?? pending.start
                    if next.up != nil { finishBox(pending, ctx) }
                }
            }
        }
        guard let dirty = result.dirty else {
            if id == .redEye { ctx.showMessage("No red pupil found in this area.") }
            return
        }
        ctx.document.updateLayer(gesture.destination.id) { result.image.apply(to: &$0) }
        ctx.invalidate(dirty)
        ctx.commit("\(id.displayName) Tool")
    }
}

final class RetouchCancellation: Sendable {
    private let cancelled = Atomic(false)
    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }
    func cancel() { cancelled.store(true, ordering: .relaxed) }
}
