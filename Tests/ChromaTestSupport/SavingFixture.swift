import AppKit
import ChromaIO
@testable import ChromaUI
import Foundation
import Synchronization

/// Runs `body` with an empty folder of its own, named by its resolved path.
@MainActor package func withSaveFolder(_ body: (URL) async throws -> Void) async throws {
    let made = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: made) }
    try await body(DocumentFile(made).url)
}

package func layerCount(_ url: URL) throws -> Int { try DocumentIO.read(from: url).layers.count }

/// Holds a worker until `open`, as a slow disk or a server that stopped responding does, and tells when it is through.
package final class WorkerGate: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private enum State { case idle, started, ended }
    private let state = Mutex(State.idle)

    package init() {}
    package func open() { gate.signal() }
    package var hasStarted: Bool { state.withLock { $0 != .idle } }
    package var hasEnded: Bool { state.withLock { $0 == .ended } }
    package func hold<T>(_ work: () throws -> T) rethrows -> T {
        state.withLock { $0 = .started }
        gate.wait()
        defer { state.withLock { $0 = .ended } }
        return try work()
    }
}

/// Someone who quits: which documents they are asked about, and what the app is told.
@MainActor package final class QuitRequest {
    package private(set) var replies: [Bool] = []
    package private(set) var reviewed: [[UUID]] = []
    /// What the person does at each review. Without one left, they cancel.
    package var steps: [([EditorSession], @escaping (Bool) -> Void) -> Void] = []
    private let delegate = ChromaAppDelegate()

    package init() {}
    package func ask(_ app: AppModel) -> NSApplication.TerminateReply {
        delegate.terminationDecision(for: app, review: { dirty, finish in
            self.reviewed.append(dirty.map(\.id))
            guard !self.steps.isEmpty else { return .terminateCancel }
            self.steps.removeFirst()(dirty, finish)
            return .terminateLater
        }, reply: { self.replies.append($0) })
    }
}
