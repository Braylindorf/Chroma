import Dispatch
import Synchronization

private let brushRasterQueue = DispatchQueue(label: "Chroma brush rasterization", qos: .userInteractive)

/// The RGB, mask and native ink brushes submit every input in order. Only completed display updates
/// are merged. Readers can finish the worker at the common session commit boundary.
final class BrushRasterWorker<Update: Sendable>: Sendable {
    private let group = DispatchGroup()
    private let pending = Mutex<Update?>(nil)
    private let cancelled = Atomic<Bool>(false)
    private let merge: @Sendable (inout Update, Update) -> Void

    init(merge: @escaping @Sendable (inout Update, Update) -> Void) { self.merge = merge }

    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }
    func cancel() { cancelled.store(true, ordering: .relaxed) }
    func drain() { group.wait() }

    func submit(_ render: @escaping @Sendable () -> Update?, notify: @escaping @MainActor @Sendable () -> Void) {
        brushRasterQueue.async(group: group) { [self] in
            guard !isCancelled, let update = render(), !isCancelled else { return }
            if put(update) { DispatchQueue.main.async { notify() } }
        }
    }

    @discardableResult func put(_ update: Update) -> Bool {
        pending.withLock { value in
            if value != nil { merge(&value!, update); return false }
            value = update
            return true
        }
    }

    func take() -> Update? { pending.withLock { value in defer { value = nil }; return value } }
}
