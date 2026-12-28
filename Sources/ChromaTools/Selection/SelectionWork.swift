import ChromaCore
import Foundation

/// The canvas distinguishes a released mask from a gesture still under the pointer.
@MainActor
package protocol QueuedSelectionTool: Tool {
    var hasReleasedSelection: Bool { get }
    /// The next press can arrive while a previous mask is still being computed.
    var hasLiveSelection: Bool { get }
}

/// A selection result is only applicable to the live document it was derived from.
struct SelectionCheckpoint: Equatable {
    let documentRevision: UInt64
    let structureRevision: Int
    let layer: LayerID?
    let selection: UInt64?
    let size: IntSize

    @MainActor init(_ ctx: any ToolContext) {
        documentRevision = ctx.documentRevision
        structureRevision = ctx.structureRevision
        layer = ctx.document.activeLayerID
        selection = ctx.document.selection?.revision
        size = ctx.document.size
    }
}

/// Serializes expensive work across sessions. A cancelled Vision request does not hold up mask painting.
actor SelectionWorker {
    static let masks = SelectionWorker()
    static let vision = SelectionWorker()

    func run(_ operation: @Sendable () throws -> SelectionChange) throws -> SelectionChange {
        try Task.checkCancellation()
        return try autoreleasepool(invoking: operation)
    }
}

enum SelectionChange: Sendable {
    case unchanged
    case noForeground
    case replace(Selection?)

    static func comparing(_ result: Selection?, with base: Selection?) -> Self {
        result?.bounds == base?.bounds && result?.mask == base?.mask ? .unchanged : .replace(result)
    }
}

@MainActor
final class SelectionWork {
    private var task: Task<Void, Never>?
    private var generation = 0
    var isRunning: Bool { task != nil }

    deinit { task?.cancel() }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    func start(in ctx: any ToolContext, on worker: SelectionWorker = .masks,
               onCancel: @escaping @Sendable () -> Void = {},
               operation: @escaping @Sendable () throws -> SelectionChange,
               completion: @escaping @MainActor (Result<SelectionChange, Error>?, any ToolContext) -> Void) {
        cancel()
        let generation = generation
        let checkpoint = SelectionCheckpoint(ctx)
        task = Task(priority: .userInitiated) { [weak self, weak ctx] in
            let result: Result<SelectionChange, Error>
            do {
                let change = try await withTaskCancellationHandler {
                    try await worker.run(operation)
                } onCancel: {
                    onCancel()
                }
                result = .success(change)
            }
            catch { result = .failure(error) }
            guard let self, generation == self.generation else { return }
            self.task = nil
            guard let ctx else { return }
            completion(checkpoint == SelectionCheckpoint(ctx) ? result : nil, ctx)
        }
    }
}

/// Keeps consecutive selections in input order while their masks are being built.
@MainActor
final class SelectionEditQueue<Preview> {
    struct Edit {
        let preview: Preview
        let canRunInline: Bool
        /// The history step, when it isn't the tool's own.
        var name: String? = nil
        let operation: @Sendable (Selection?) throws -> SelectionChange
    }

    private let name: String
    private let work = SelectionWork()
    private var queued: [Edit] = []
    private var running: Edit?
    private var checkpoint: SelectionCheckpoint?

    init(name: String) { self.name = name }

    var isRunning: Bool { work.isRunning }
    var hasSeveral: Bool { isRunning && !queued.isEmpty }
    var preview: Preview? { queued.last?.preview ?? running?.preview }

    func beginGesture(in ctx: any ToolContext) {
        if !matches(ctx) { cancel() }
        checkpoint = SelectionCheckpoint(ctx)
    }

    func matches(_ ctx: any ToolContext) -> Bool { checkpoint == SelectionCheckpoint(ctx) }

    /// Escape drops one edit. Only the oldest edit can be running on the worker.
    func cancelLatest() {
        if queued.isEmpty { cancel() } else { queued.removeLast() }
    }

    func cancel() {
        work.cancel()
        queued.removeAll()
        running = nil
        checkpoint = nil
    }

    /// Finishes every released edit on the calling thread, in order, so a command or a tool switch sees the
    /// selection the user made (commands wait for tools, as they do for paint). Edits made stale by an
    /// intervening change are dropped.
    func finish(in ctx: any ToolContext) {
        var pending = queued
        if let running { pending.insert(running, at: 0) }
        let current = matches(ctx)
        work.cancel()
        queued.removeAll()
        running = nil
        guard current, !pending.isEmpty else { checkpoint = nil; return }
        for edit in pending {
            let change = attempt(in: ctx) { try edit.operation(ctx.document.selection) }
            if case .replace(let result) = change { SelectionGesture.publish(result, in: ctx, name: edit.name ?? name) }
        }
        checkpoint = SelectionCheckpoint(ctx)
        ctx.invalidateOverlay()
    }

    /// A click can deselect immediately unless a preceding shape is still building its mask.
    func submitShape(_ preview: Preview, click: Bool, feather: Double, in ctx: any ToolContext,
                     make: @escaping @Sendable (Selection?) -> Selection?) {
        beginGesture(in: ctx)
        let small = ctx.document.size.area <= SelectionGesture.inlineColorArea && feather <= 16
        submit(Edit(preview: preview, canRunInline: click || small) { base in
            .comparing(make(base), with: base)
        }, in: ctx)
    }

    func submit(_ edit: Edit, in ctx: any ToolContext) {
        guard ctx.allowsNewSelection() else { ctx.invalidateOverlay(); return }
        queued.append(edit)
        if isRunning { ctx.invalidateOverlay() }
        else { startNext(in: ctx) }
    }

    private func startNext(in ctx: any ToolContext) {
        guard !queued.isEmpty else { return }
        let edit = queued.removeFirst()
        let base = ctx.document.selection
        let operation = edit.operation
        if edit.canRunInline {
            complete(attempt(in: ctx) { try operation(base) }, of: edit, in: ctx)
        } else {
            running = edit
            work.start(in: ctx, operation: { try operation(base) }) { [weak self] outcome, ctx in
                guard let self else { return }
                self.running = nil
                if let outcome {
                    self.complete(self.attempt(in: ctx) { try outcome.get() }, of: edit, in: ctx)
                } else {
                    self.cancel()
                    ctx.invalidateOverlay()
                }
            }
        }
    }

    private func attempt(in ctx: any ToolContext, _ work: () throws -> SelectionChange) -> SelectionChange? {
        do { return try work() }
        catch is CancellationError { return nil }
        catch { ctx.showMessage("\(error)"); return nil }
    }

    private func complete(_ change: SelectionChange?, of edit: Edit, in ctx: any ToolContext) {
        if case .replace(let result) = change { SelectionGesture.publish(result, in: ctx, name: edit.name ?? name) }
        checkpoint = SelectionCheckpoint(ctx)
        startNext(in: ctx)
        ctx.invalidateOverlay()
    }
}
