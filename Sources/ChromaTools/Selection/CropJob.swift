import ChromaCore
import Dispatch
import Foundation
import Synchronization

/// A single serial queue bounds the number of document-sized crop results being made across sessions.
private let cropQueue = DispatchQueue(label: "Chroma crop", qos: .userInitiated)

/// Commands can drain a submitted crop without waiting for its main-actor notification.
final class CropJob<Output: Sendable, Mapping: Sendable>: Sendable {
    typealias Operation = @Sendable (() -> Bool) throws -> Output
    typealias Delivery = Result<Output, Error>
    private let group = DispatchGroup()
    private let storage = Mutex<Delivery?>(nil)
    private let cancelled = Atomic(false)
    private let checkpoint: SelectionCheckpoint
    let mapping: Mapping

    @MainActor
    init(in ctx: any ToolContext, mapping: Mapping, operation: @escaping Operation,
         notify: @escaping @MainActor @Sendable (CropJob) -> Void) {
        self.mapping = mapping
        checkpoint = SelectionCheckpoint(ctx)
        cropQueue.async(group: group) { [self] in
            guard !cancelled.load(ordering: .relaxed) else { return }
            let result = Result { try operation { !self.cancelled.load(ordering: .relaxed) } }
            storage.withLock { $0 = result }
        }
        group.notify(queue: .main) { [weak self] in
            if let self { MainActor.assumeIsolated { notify(self) } }
        }
    }

    @MainActor
    func result(in ctx: any ToolContext) -> Delivery? {
        guard checkpoint == SelectionCheckpoint(ctx) else { return nil }
        return storage.withLock { $0 }
    }

    func cancel() { cancelled.store(true, ordering: .relaxed) }
    func wait() { group.wait() }
}
