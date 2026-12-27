import ChromaIO
import Foundation
import Synchronization

/// What one save or export may replace: the files the person agreed to replace, or the one the window knows. The writer
/// asks it before each replacement and reports each one. Stopping needs the same lock, so nothing here holds it while
/// it looks at a file.
nonisolated final class WriteClaim: ReplacementPolicy {
    struct Change: Sendable { let url: URL, replaced: FileRecord, written: FileRecord }

    private struct State {
        var expected: [String: FileRecord] = [:]
        /// Replacements that no window has heard of yet.
        var changes: [Change] = []
        /// Where the writer was told to go ahead and hasn't reported back.
        var underway: (url: URL, file: FileRecord)?
        var isStopped = false
    }
    private let state = Mutex(State())

    /// Allows replacing `file`, or only a free name if `file` recorded none, at `url`.
    func allow(_ file: FileRecord, at url: URL) {
        state.withLock { $0.expected[url.path] = file }
    }

    func expected(at url: URL) -> FileRecord? { state.withLock { $0.expected[url.path] } }

    /// From here on nothing more is replaced. A replacement that is underway still completes or fails.
    func stop() { state.withLock { $0.isStopped = true } }
    var isStopped: Bool { state.withLock { $0.isStopped } }

    /// The replacements since the last call, oldest first.
    func takeChanges() -> [Change] {
        state.withLock { state in
            defer { state.changes = [] }
            return state.changes
        }
    }

    /// Where the write was stopped in the middle of replacing `file`, so nobody knows yet which version is there.
    var doubtful: (url: URL, file: FileRecord)? { state.withLock { $0.isStopped ? $0.underway : nil } }

    func replacement(at destination: URL) -> Replacement? {
        guard let expected = state.withLock({ $0.expected[destination.path] }) else {
            // One path is the writer's own scratch file.
            return .replacesFile
        }
        guard expected.isStill(at: destination) else { return nil }
        return state.withLock { state in
            guard !state.isStopped else { return nil }
            state.underway = (destination, expected)
            return expected.exists ? .replacesFile : .takesFreeName
        }
    }

    func didReplace(_ destination: URL, with file: stat) {
        state.withLock { state in
            guard let expected = state.expected[destination.path] else { return }
            let written = FileRecord(file, like: expected)
            state.underway = nil
            state.changes.append(Change(url: destination, replaced: expected, written: written))
            state.expected[destination.path] = written
        }
    }
}
