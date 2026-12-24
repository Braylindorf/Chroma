import Foundation

/// The manifest codec and effect compositor recurse through groups. A dispatch worker's
/// stack can run out well below the file formats' nesting limits. Inspect the tree
/// iteratively before entering either, and reserve a larger stack only for deep trees.
package enum LayerTreeStack {
    package static let maximumDepth = 255

    package static func needsWorker(_ document: Document) throws -> Bool {
        var deep = false
        for (layer, depth) in document.layerTree where depth >= 4 && layer.children != nil {
            guard depth < maximumDepth else { throw StackError.tooDeep }
            deep = true
        }
        return deep
    }

    private enum StackError: LocalizedError {
        case tooDeep, unavailable
        var errorDescription: String? {
            switch self {
            case .tooDeep: "Chroma supports up to \(maximumDepth) nested groups."
            case .unavailable: "Chroma could not reserve enough memory to process nested groups."
            }
        }
    }

    /// Synchronous ownership transfer. The caller waits for the thread to exit before
    /// accessing the result. Keep file replacement and task-local policy on the caller.
    package static func run<T>(ifNeeded needed: Bool = true, _ body: @escaping @Sendable () throws -> T) throws -> T {
        guard needed else { return try body() }
        let work = Work(body)
        var attributes = pthread_attr_t()
        guard pthread_attr_init(&attributes) == 0 else { throw StackError.unavailable }
        defer { pthread_attr_destroy(&attributes) }
        var thread: pthread_t?
        guard pthread_attr_setstacksize(&attributes, 64 << 20) == 0,
              pthread_create(&thread, &attributes, { pointer in
                  let job = Unmanaged<Job>.fromOpaque(pointer).takeUnretainedValue()
                  autoreleasepool { job.execute() }
                  return nil
              }, Unmanaged.passUnretained(work).toOpaque()) == 0, let thread else {
            throw StackError.unavailable
        }
        pthread_join(thread, nil)
        return try work.result!.get()
    }

    private class Job { func execute() {} }
    private final class Work<T>: Job {
        let body: @Sendable () throws -> T
        var result: Result<T, Error>?
        init(_ body: @escaping @Sendable () throws -> T) { self.body = body }
        override func execute() { result = Result(catching: body) }
    }
}
