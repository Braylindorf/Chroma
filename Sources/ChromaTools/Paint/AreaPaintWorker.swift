import Dispatch
import os
import Synchronization

/// Runs one area operation at a time and keeps only the newest waiting request.
/// A gradient can update its guide at pointer speed while the pixels catch up.
final class AreaPaintWorker<Request: Sendable, Output: Sendable>: Sendable {
    private struct Mailbox {
        var request: Request?
        var result: Output?
        var running = false
        var notifying = false
        var cancelled = false
    }

    private let queue: DispatchQueue
    let tasks = DispatchGroup()
    private let mailbox = Mutex(Mailbox())
    private let render: @Sendable (Request) -> Output
    private let notify: @MainActor @Sendable () -> Void
    private let signpost = OSSignposter(subsystem: "com.bsuite.chroma", category: "input")

    init(queue: DispatchQueue = DispatchQueue(label: "Chroma area paint", qos: .userInitiated),
         render: @escaping @Sendable (Request) -> Output,
         notify: @escaping @MainActor @Sendable () -> Void) {
        self.queue = queue
        self.render = render
        self.notify = notify
    }

    func submit(_ request: Request) {
        let start = mailbox.withLock { state in
            guard !state.cancelled else { return false }
            state.request = request
            guard !state.running else { return false }
            state.running = true
            return true
        }
        if start { queue.async(group: tasks) { [self] in run() } }
    }

    private func run() {
        while let request = mailbox.withLock({ state -> Request? in
            let next = state.request
            state.request = nil
            if next == nil { state.running = false }
            return next
        }) {
            let interval = signpost.beginInterval("rasterize area paint")
            let result = render(request)
            signpost.endInterval("rasterize area paint", interval)
            let shouldNotify = mailbox.withLock { state in
                guard !state.cancelled else { return false }
                state.result = result
                guard !state.notifying else { return false }
                state.notifying = true
                return true
            }
            if shouldNotify { DispatchQueue.main.async { [notify] in notify() } }
        }
    }

    func takeResult() -> Output? {
        mailbox.withLock { state in
            let result = state.result
            state.result = nil
            state.notifying = false
            return result
        }
    }

    func drain() { tasks.wait() }

    func cancel() {
        mailbox.withLock { state in
            state.cancelled = true
            state.request = nil
            state.result = nil
        }
    }
}
