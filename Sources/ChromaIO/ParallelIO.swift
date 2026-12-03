import Dispatch
import Foundation

enum ParallelIO {
    static let workers = max(1, ProcessInfo.processInfo.activeProcessorCount)

    /// Each worker initializes only its assigned result slots. The dispatch barrier is also
    /// the lifetime boundary for any borrowed source buffers used by the caller.
    static func collect<T: Sendable>(count: Int, _ body: @Sendable (Int) -> T) -> [T] {
        let parallelism = min(workers, count)
        guard parallelism > 1 else { return (0..<count).map(body) }
        return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            let slots = Slots(pointer: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: parallelism) { worker in
                for index in stride(from: worker, to: count, by: parallelism) {
                    slots.pointer.advanced(by: index).initialize(to: body(index))
                }
            }
            initialized = count
        }
    }

    static func tryCollect<T: Sendable>(count: Int, _ body: @Sendable (Int) throws -> T) throws -> [T] {
        let results = collect(count: count) { index in Result { try body(index) } }
        return try results.map { try $0.get() }
    }

    private struct Slots<T>: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<T>
    }
}
