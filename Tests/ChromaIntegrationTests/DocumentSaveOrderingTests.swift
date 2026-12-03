import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import Synchronization
import Testing

@MainActor @Suite(.serialized) struct DocumentSaveOrderingTests {
    @Test(arguments: [true, false])
    func closeSaveWaitsForOlderSnapshot(sameSession: Bool) async throws {
        try await checkOrderedSaves(sameSession: sameSession, differentSpelling: false)
    }

    @Test func newDestinationCaseAliasesSerializeAcrossWindows() async throws {
        let directory = FileManager.default.temporaryDirectory
        guard try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false else { return }
        try await checkOrderedSaves(sameSession: false, differentSpelling: true)
    }

    private func checkOrderedSaves(sameSession: Bool, differentSpelling: Bool) async throws {
        let spec = NewDocumentSpec(size: .init(width: 4, height: 4), background: .white, colorMode: .cmyk)
        let app = AppModel()
        let session = app.createDocument(spec)
        let closing = sameSession ? session : app.createDocument(spec)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        let release = DispatchSemaphore(value: 0)
        let started = AsyncStream<Void>.makeStream(), completed = AsyncStream<Int>.makeStream()
        let order = Mutex<[Int]>([])
        DocumentActions.write(session, to: url, format: .psd, writer: { doc, _, target in
            started.continuation.yield(())
            release.wait()
            try DocumentActions.exportDocument(doc, format: .psd, options: .init(), to: target)
        }) { ok in
            #expect(ok)
            order.withLock { $0.append(1) }
            completed.continuation.yield(1)
        }
        var begin = started.stream.makeAsyncIterator()
        _ = await begin.next()
        closing.fileURL = differentSpelling ? url.deletingLastPathComponent().appending(path: url.lastPathComponent.lowercased()) : url
        closing.newLayer()
        // The same save entry point called by the window's Save response.
        DocumentActions.save(closing) { ok in
            #expect(ok)
            order.withLock { $0.append(2) }
            completed.continuation.yield(2)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(session.isSaving && closing.isSaving)
        #expect(order.withLock { $0.isEmpty })
        release.signal()
        var done = completed.stream.makeAsyncIterator()
        _ = await done.next()
        _ = await done.next()
        #expect(order.withLock { $0 } == [1, 2])
        #expect(try DocumentIO.read(from: url).layers.count == 2)
        #expect(!closing.isDirty && !closing.isSaving && !session.isSaving)
    }

    @Test(arguments: [true, false])
    func quitAwaitsSaveThenReviewsUndoState(undoDuringSave: Bool) async throws {
        let app = AppModel()
        let session = app.createDocument(.init(size: .init(width: 4, height: 4)))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        session.markSaved(to: url)
        if undoDuringSave { session.newLayer() }
        let gate = DispatchSemaphore(value: 0)
        let saved = AsyncStream<Bool>.makeStream()
        DocumentActions.write(session, to: url, format: .chroma, writer: { doc, _, target in
            gate.wait()
            try DocumentIO.writeNative(doc, to: target)
        }) { saved.continuation.yield($0) }
        if undoDuringSave { session.undo() }
        #expect(!session.isDirty && session.isSaving)
        let finished = AsyncStream<Bool>.makeStream()
        var reviewed = false
        // A write can also outlive its window. Quit waits even with no open sessions.
        let decision = ChromaAppDelegate().terminationDecision(sessions: { undoDuringSave ? [session] : [] }, review: { dirty, _ in
            reviewed = dirty.map(\.id) == [session.id] && !session.isSaving
            return .terminateCancel
        }, reply: { finished.continuation.yield($0) })
        #expect(decision == .terminateLater)
        #expect(!reviewed)
        gate.signal()
        var writes = saved.stream.makeAsyncIterator()
        #expect(await writes.next() == true)
        if decision == .terminateLater {
            var result = finished.stream.makeAsyncIterator()
            #expect(await result.next() == !undoDuringSave)
            #expect(reviewed == undoDuringSave)
        }
    }
}
