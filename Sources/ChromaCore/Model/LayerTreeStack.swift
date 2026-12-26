import Foundation

/// The manifest codec and effect compositor recurse through groups. A dispatch worker's
/// stack can run out well below the file formats' nesting limits. Inspect the tree
/// iteratively before entering either, and reserve a larger stack only for deep trees.
package enum LayerTreeStack {
    package static let maximumDepth = 255

    // A generic element that need not be Copyable forces the subscript to borrow even a
    // large, copyable Layer. Reading layers[index].children directly can copy the whole layer.
    private static func withElement<T: ~Copyable, R>(_ span: Span<T>, _ index: Int, _ body: (borrowing T) -> R) -> R {
        body(span[index])
    }

    package static func needsWorker(_ document: Document) throws -> Bool {
        // Each entry keeps the siblings to resume after a group. The file limit bounds this
        // stack even for malformed documents. Inspect only the group case on each layer.
        var parents = InlineArray<255, (layers: [Layer], next: Int)?>(repeating: nil)
        assert(parents.count == maximumDepth)
        var layers = document.layers
        var index = 0
        var depth = 0
        var deep = false
        while true {
            if index == layers.count {
                guard depth > 0 else { return deep }
                depth -= 1
                (layers, index) = parents[depth]!
                continue
            }
            let current = index
            index += 1
            let children = withElement(layers.span, current) { $0.children }
            guard let children else { continue }
            guard depth < maximumDepth else { throw StackError.tooDeep }
            if depth >= 4 { deep = true }
            guard !children.isEmpty else { continue }
            parents[depth] = (layers, index)
            depth += 1
            layers = children
            index = 0
        }
    }

    /// Walk in document order after selecting the stack with needsWorker. Hidden descendants
    /// also participate in structure and damage comparisons.
    package static func visit(_ layers: [Layer], _ body: (borrowing Layer) -> Void) {
        for index in layers.indices {
            let children = withElement(layers.span, index) { layer in
                body(layer)
                return layer.children
            }
            if let children { visit(children, body) }
        }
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
