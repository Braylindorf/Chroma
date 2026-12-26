// Off-main-thread work for live drags.
import Dispatch
import Foundation

/// Makes a drag's previews on a background queue so that a pointer event only submits the next one.
///
/// While one is being made, only the newest waiting request is kept. A finished result is delivered even when a
/// newer request has overtaken it, so a drag whose events outrun the worker still shows its progress.
final class PreviewWorker<Output: Sendable>: @unchecked Sendable {
    private struct Request {
        let generation: UInt64
        let make: @Sendable () -> Output
        let deliver: @MainActor @Sendable (Output, UInt64) -> Void
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: Request?
    @MainActor private var delivered: UInt64 = 0
    private var ready: (@MainActor @Sendable () -> Void)?
    private var draining = false
    private var latest: UInt64 = 0
    private var cancelled: UInt64 = 0

    init(_ label: String) { queue = DispatchQueue(label: label, qos: .userInteractive) }

    /// Whether nothing has been cancelled since this request. Results arrive in the order they were requested.
    func isLive(_ generation: UInt64) -> Bool { lock.withLock { generation > cancelled } }

    /// A delivered preview can be rejected by the tool even though the worker has finished it.
    @MainActor var hasPendingResult: Bool {
        lock.withLock { latest > cancelled && latest > delivered }
    }

    /// Queues `make`, replacing any request that hasn't started. `deliver` runs on the main actor with the result and
    /// the request's generation, unless `cancel()` came first.
    func submit(_ make: @escaping @Sendable () -> Output, deliver: @escaping @MainActor @Sendable (Output, UInt64) -> Void) {
        let start: Bool = lock.withLock {
            latest &+= 1
            ready = nil
            pending = Request(generation: latest, make: make, deliver: deliver)
            let idle = !draining
            draining = true
            return idle
        }
        guard start else { return }
        queue.async { [self] in drain() }
    }

    /// Drops queued work; anything being made is discarded when it finishes.
    func cancel() {
        lock.withLock {
            latest &+= 1
            cancelled = latest
            pending = nil
            ready = nil
        }
    }

    /// A command needs the last request before the main queue can deliver it.
    @MainActor func finishLatest() {
        queue.sync {}
        let delivery = lock.withLock { ready }
        delivery?()
    }

    private func drain() {
        while let request: Request = lock.withLock({
            let next = pending
            pending = nil
            if next == nil { draining = false }
            return next
        }) {
            let output = request.make()
            let deliver = request.deliver, generation = request.generation
            let delivery: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self, generation > delivered, isLive(generation) else { return }
                delivered = generation
                lock.withLock { if generation == latest { ready = nil } }
                deliver(output, generation)
            }
            guard lock.withLock({
                if generation == latest { ready = delivery }
                return generation > cancelled
            }) else { continue }
            DispatchQueue.main.async(execute: delivery)
        }
    }
}
