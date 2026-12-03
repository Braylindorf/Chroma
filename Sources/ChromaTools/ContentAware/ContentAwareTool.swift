import ChromaCore
import Dispatch
import Foundation

@MainActor
class ContentAwareTool: Tool {
    let id: ToolID
    private var job: Job?

    private final class Job {
        let edit: ContentAwareEdit
        let revision: UInt64
        let structure: Int
        let name: String
        let cancellation = RetouchCancellation()
        var worker: AreaPaintWorker<Void, Result<ContentAwareEdit.Result, any Error>>?

        @MainActor init(edit: ContentAwareEdit, ctx: any ToolContext, name: String) {
            self.edit = edit
            revision = ctx.documentRevision
            structure = ctx.structureRevision
            self.name = name
        }

        deinit {
            cancellation.cancel()
            worker?.cancel()
        }
    }

    init(_ id: ToolID) { self.id = id }
    var isFilling: Bool { job != nil }
    var hasPendingState: Bool { isFilling }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {}
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }
    func cursor(at point: CGPoint, _ ctx: any ToolContext) -> ToolCursor { cursor(ctx) }
    func overlay(_ ctx: any ToolContext) -> [OverlayItem] { [] }

    func edit(_ ctx: any ToolContext, sampleAllLayers: Bool) -> ContentAwareEdit? {
        if let reason = id.unavailableReason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
            ctx.showMessage(reason)
            return nil
        }
        guard let target = PaintDestination(ctx, allowsExact16: true) else { return nil }
        let options = id == .remove ? ContentAwareOptions() : ctx.options.contentAware
        return ContentAwareEdit(destination: target,
                                sample: sampleAllLayers && !target.isMask ? ctx.contentAwareCompositeSource() : nil,
                                options: options,
                                mode: ctx.document.colorMode)
    }

    func start(_ edit: ContentAwareEdit, named name: String, _ ctx: any ToolContext,
               prepare: @escaping @Sendable (RetouchCancellation) throws -> (ContentAwareEdit.Kind, ContentAwareMask)) {
        let job = Job(edit: edit, ctx: ctx, name: name)
        self.job = job
        let cancellation = job.cancellation
        let render: @Sendable () -> Result<ContentAwareEdit.Result, any Error> = {
            Result {
                try cancellation.check()
                let (kind, area) = try prepare(cancellation)
                return try edit.apply(kind, hole: area, cancellation: cancellation)
            }
        }
        if ctx.supportsDeferredBrushCommit {
            let worker = AreaPaintWorker<Void, Result<ContentAwareEdit.Result, any Error>>(render: { _ in render() },
                                                                                          notify: { [weak self, weak job, weak ctx] in
                guard let self, let job, let ctx else { return }
                self.publish(job, ctx)
            })
            job.worker = worker
            ctx.setContentAwareProgress(name)
            worker.submit(())
        } else {
            apply(render(), from: job, ctx)
        }
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let job else { return }
        job.cancellation.cancel()
        job.worker?.cancel()
        self.job = nil
        ctx.setContentAwareProgress(nil)
    }

    func commitPending(_ ctx: any ToolContext) { finish(ctx, until: .now() + .seconds(4)) }

    // The command boundary supplies the layer IDs it will remove. A result for that layer has
    // nowhere to publish. Other commands finish released edits before capturing their snapshot.
    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        if let job, layers.contains(job.edit.destination.id) { cancelPending(ctx) }
        else { commitPending(ctx) }
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        // For history and other readers, publish only already-completed work. The history boundary
        // then cancels a worker that is still running and preserves any existing redo entry.
        if !includeInProgress, let job { publish(job, ctx) }
    }

    func deactivate(_ ctx: any ToolContext) { resolvePendingBeforeCommand(removing: [], ctx) }

    func finish(_ ctx: any ToolContext, until deadline: DispatchTime) {
        while let job, let worker = job.worker {
            guard worker.tasks.wait(timeout: deadline) == .success else {
                cancelPending(ctx)
                ctx.showMessage("The fill took too long. Work on smaller regions.")
                return
            }
            publish(job, ctx)
            if self.job === job { cancelPending(ctx) }
        }
    }

    func didFinish(_ ctx: any ToolContext) {}

    private func publish(_ job: Job, _ ctx: any ToolContext) {
        guard self.job === job, let result = job.worker?.takeResult() else { return }
        apply(result, from: job, ctx)
    }

    private func apply(_ result: Result<ContentAwareEdit.Result, any Error>, from job: Job, _ ctx: any ToolContext) {
        self.job = nil
        ctx.setContentAwareProgress(nil)
        let target = job.edit.destination
        guard ctx.documentRevision == job.revision, ctx.structureRevision == job.structure,
              target.isCurrent(ctx, revision: target.initialRevision) else {
            cancelPending(ctx)
            return
        }
        switch result {
        case .success(let result):
            var changed = false
            ctx.document.updateLayer(target.id) { layer in
                result.image.apply(to: &layer)
                changed = target.revision(of: layer) != target.initialRevision
            }
            if let selection = result.selection, selection.mask != ctx.document.selection?.mask {
                ctx.document.selection = selection
                changed = true
            }
            if changed {
                ctx.invalidate(result.dirty)
                ctx.commit(job.name)
            }
        case .failure(let error):
            if !(error is CancellationError) { ctx.showMessage(error.localizedDescription) }
        }
        didFinish(ctx)
    }
}
