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

    /// A save through a link replaces the linked file, so it has to wait for a save that names the file itself.
    @Test(arguments: [true, false])
    func savesThroughALinkWaitForTheFileItNames(linkFirst: Bool) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        let links = folder.appending(path: "Links")
        try files.createDirectory(at: links, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appending(path: "Picture.chroma"), link = links.appending(path: "Alias.chroma")
        let app = AppModel(), spec = NewDocumentSpec(size: .init(width: 4, height: 4), background: .white)
        let older = app.createDocument(spec), newer = app.createDocument(spec)
        try DocumentIO.writeNative(older.document, to: file)
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        newer.newLayer()

        let release = DispatchSemaphore(value: 0)
        let started = AsyncStream<Void>.makeStream(), completed = AsyncStream<Int>.makeStream()
        DocumentActions.write(older, to: linkFirst ? link : file, format: .chroma, writer: { doc, _, target in
            started.continuation.yield(())
            release.wait()
            try DocumentIO.writeNative(doc, to: target)
        }) { _ in completed.continuation.yield(1) }
        var begin = started.stream.makeAsyncIterator()
        _ = await begin.next()
        DocumentActions.write(newer, to: linkFirst ? file : link, format: .chroma) { _ in completed.continuation.yield(2) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(newer.isSaving, "the newer save didn't wait")
        release.signal()
        var done = completed.stream.makeAsyncIterator()
        #expect(await [done.next(), done.next()] == [1, 2])
        #expect(try DocumentIO.read(from: file).layers.count == 2, "the older save replaced the newer one")
        #expect(try files.destinationOfSymbolicLink(atPath: link.path) == file.path)
    }

    @Test func aQueuedSaveUsesTheDestinationItWaitedFor() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appending(path: "Picture.chroma"), link = folder.appending(path: "Alias.chroma")
        let other = folder.appending(path: "Other.chroma")
        let app = AppModel(), session = app.createDocument(.init(size: .init(width: 4, height: 4)))
        try DocumentIO.writeNative(session.document, to: file)
        try files.copyItem(at: file, to: other)
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        session.newLayer()
        let started = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        DocumentActions.write(session, to: link, format: .chroma, writer: { doc, _, target in
            started.continuation.yield(())
            release.wait()
            try DocumentIO.writeNative(doc, to: target)
        }, completion: nil)
        var begin = started.stream.makeAsyncIterator()
        _ = await begin.next()
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: other)
        session.newLayer()
        let saved = await withCheckedContinuation { reply in
            DocumentActions.save(session) { reply.resume(returning: $0) }
            release.signal()
        }
        #expect(saved)
        #expect(try DocumentIO.read(from: file).layers.count == 3)
        #expect(try DocumentIO.read(from: other).layers.count == 1)
        #expect(try app.open(file) === session)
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
