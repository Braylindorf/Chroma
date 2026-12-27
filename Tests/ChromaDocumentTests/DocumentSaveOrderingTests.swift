import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Synchronization
import Testing

@MainActor @Suite(.serialized) struct DocumentSaveOrderingTests {
    @Test func exportRefusesARedirectedPanelDestination() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let target = DocumentFile(folder.appending(path: "Chosen.png")).url
        let other = folder.appending(path: "Other.chroma")
        let original = Data("unrelated".utf8)
        try original.write(to: other)
        try files.createSymbolicLink(at: target, withDestinationURL: other)
        let document = Document(size: .init(width: 4, height: 4))
        #expect(throws: IOError.self) {
            try DocumentActions.exportDocument(document, format: .png, options: .init(), to: target)
        }
        #expect(try Data(contentsOf: other) == original)
    }

    @Test(arguments: [false, true], [false, true])
    func saveRefusesALinkSubstitutedForTheResolvedEntry(queued: Bool, redirectFolder: Bool) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        let source = folder.appending(path: "Source"), destination = folder.appending(path: "Other")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = source.appending(path: "Picture.chroma"), other = destination.appending(path: "Picture.chroma")
        try DocumentIO.writeNative(Document(size: .init(width: 4, height: 4)), to: file)
        try DocumentIO.writeNative(Document(size: .init(width: 9, height: 9)), to: other)
        let untouched = try Data(contentsOf: other)
        let session = try AppModel().open(file)
        let original = try #require(session.fileURL)
        // Present a failed save as a sheet on this session's own window.
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SessionWindows.shared.register(window, for: session)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            SessionWindows.shared.unregister(window)
            window.close()
        }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        if queued {
            let written = AsyncStream<Void>.makeStream()
            DocumentActions.write(session, to: original, format: .chroma, writer: { doc, _, target in
                try DocumentIO.writeNative(doc, to: target)
                written.continuation.yield(())
                release.wait()
            }, completion: nil)
            var started = written.stream.makeAsyncIterator()
            _ = await started.next()
        }
        session.newLayer()
        let entry = redirectFolder ? source : file
        let redirect = redirectFolder ? destination : other
        try files.moveItem(at: entry, to: folder.appending(path: "Moved"))
        try files.createSymbolicLink(at: entry, withDestinationURL: redirect)
        let saved = await withCheckedContinuation { reply in
            DocumentActions.save(session) { reply.resume(returning: $0) }
            release.signal()
        }
        #expect(!saved && session.isDirty && !session.isSaving)
        #expect(session.fileURL == original)
        #expect(try files.destinationOfSymbolicLink(atPath: entry.path) == redirect.path)
        #expect(try Data(contentsOf: other) == untouched)
    }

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
        let window = DocumentWindow(newer)
        defer { window.close() }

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
        #expect(newer.isSaving && window.question == nil, "the newer save didn't wait")
        release.signal()
        #expect(await eventually(within: 10) { window.question != nil })
        window.answer(.alertSecondButtonReturn)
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
        let closing = sameSession ? session : app.createDocument(spec), window = DocumentWindow(closing)
        defer { window.close() }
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
        let destination = differentSpelling ? url.deletingLastPathComponent().appending(path: url.lastPathComponent.lowercased()) : url
        closing.newLayer()
        let finished: (Bool) -> Void = { ok in
            #expect(ok)
            order.withLock { $0.append(2) }
            completed.continuation.yield(2)
        }
        if sameSession {
            // The same save entry point called by the window's Save response.
            closing.fileURL = destination
            DocumentActions.save(closing, completion: finished)
        } else {
            // Another window takes the file over with Save As, and is asked about the version it finds there.
            DocumentActions.write(closing, to: destination, format: .psd, completion: finished)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(session.isSaving && closing.isSaving)
        #expect(order.withLock { $0.isEmpty } && window.question == nil)
        release.signal()
        if !sameSession {
            #expect(await eventually(within: 10) { window.question != nil })
            window.answer(.alertSecondButtonReturn)
        }
        var done = completed.stream.makeAsyncIterator()
        _ = await done.next()
        _ = await done.next()
        #expect(order.withLock { $0 } == [1, 2])
        #expect(try DocumentIO.read(from: url).layers.count == 2)
        #expect(!closing.isDirty && !closing.isSaving && !session.isSaving)
        #expect(app.sessions.filter(\.canSaveInPlace).map(\.id) == [closing.id], "a file belongs to one window")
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
        if !undoDuringSave { app.close(session) }
        let decision = ChromaAppDelegate().terminationDecision(for: app, review: { dirty, _ in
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

    /// A document with one unsaved edit, in a closable window of its own.
    private func editedDocument() throws -> (session: EditorSession, window: NSWindow, url: URL) {
        _ = NSApplication.shared
        MainRunLoop.keepRunning()
        let session = AppModel().createDocument(.init(size: .init(width: 4, height: 4)))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        session.markSaved(to: url)
        session.newLayer()
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SessionWindows.shared.register(window, for: session)
        return (session, window, url)
    }

    /// Starts a save that holds its writer until `gate` is signaled.
    private func save(_ session: EditorSession, to url: URL, after gate: DispatchSemaphore, fails: Bool = false) {
        DocumentActions.write(session, to: url, format: .psd, writer: { doc, _, target in
            gate.wait()
            if fails { throw IOError.writeFailed("the disk is full") }
            try DocumentActions.exportDocument(doc, format: .psd, options: .init(), to: target)
        }, completion: nil)
    }

    private func texts(in sheet: NSWindow?) -> [String] {
        func labels(_ view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
        }
        return sheet?.contentView.map(labels) ?? []
    }

    private func asksToSave(_ window: NSWindow) -> Bool {
        texts(in: window.attachedSheet).contains { $0.hasPrefix("Do you want to save the changes") }
    }

    @Test(arguments: [false, true])
    func closeWaitsForTheSaveThatCoversTheEdits(savesAgain: Bool) async throws {
        let (session, window, url) = try editedDocument()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            gate.signal()
            for sheet in window.sheets { window.endSheet(sheet) }
            window.close()
        }
        var closes = 0
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                              queue: nil) { _ in MainActor.assumeIsolated { closes += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        save(session, to: url, after: gate)
        #expect(session.isDirty && session.isSaving)
        window.performClose(nil)
        window.performClose(nil)
        try #require(window.attachedSheet == nil, "asked to save edits that are already being saved")
        if savesAgain {
            session.newLayer()
            save(session, to: url, after: gate)
            gate.signal()
        }
        gate.signal()
        // A slow save first shows that it is still running, in a sheet that goes away by itself.
        #expect(await eventually { closes > 0 || asksToSave(window) })
        await DocumentActions.waitForWrites()
        #expect(closes == 1 && window.attachedSheet == nil && !session.isDirty)
        #expect(try DocumentIO.read(from: url).layers.count == (savesAgain ? 3 : 2))
    }

    enum Unsaved: CaseIterable { case laterEdit, undo, failure }

    /// Whatever the save leaves unsaved is asked about once, after the save has finished.
    @Test(arguments: Unsaved.allCases)
    func closeAsksOnceAboutWhatASaveLeaves(_ unsaved: Unsaved) async throws {
        let (session, window, url) = try editedDocument()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            for sheet in window.sheets { window.endSheet(sheet) }
            SessionWindows.shared.unregister(window)
            window.close()
        }
        save(session, to: url, after: gate, fails: unsaved == .failure)
        switch unsaved {
        case .laterEdit: session.newLayer()
        case .undo: session.undo()
        case .failure: break
        }
        // Close twice, then ask again as Quit does. Each of them needs the one answer.
        var answers: [Bool] = []
        window.performClose(nil)
        window.performClose(nil)
        DocumentActions.confirmClose(session, in: window) { answers.append($0) }
        try #require(window.attachedSheet == nil, "asked before the save finished")
        gate.signal()
        if unsaved == .failure {
            #expect(await eventually { texts(in: window.attachedSheet).contains { $0.contains("the disk is full") } })
            let error = try #require(window.attachedSheet)
            window.endSheet(error, returnCode: .alertFirstButtonReturn)
        }
        #expect(await eventually { asksToSave(window) })
        #expect(session.isDirty && !session.isSaving && answers.isEmpty)
        window.endSheet(try #require(window.attachedSheet), returnCode: .alertSecondButtonReturn)
        #expect(await eventually { !answers.isEmpty })
        // A second question would be next in the window's queue of sheets.
        #expect(answers == [false] && window.attachedSheet == nil)
        #expect(SessionWindows.shared.window(for: session) === window)
        // Cancelling settles this close only.
        window.performClose(nil)
        DocumentActions.confirmClose(session, in: window) { answers.append($0) }
        #expect(asksToSave(window))
        window.endSheet(try #require(window.attachedSheet), returnCode: .alertSecondButtonReturn)
        #expect(await eventually { answers.count == 2 })
        #expect(answers == [false, false])
    }

    @Test func aWindowThatClosesDuringTheWaitIsNotAsked() async throws {
        let (session, window, url) = try editedDocument()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            for sheet in window.sheets { window.endSheet(sheet) }
            window.close()
        }
        save(session, to: url, after: gate)
        session.newLayer()
        var answers: [Bool] = []
        DocumentActions.confirmClose(session, in: window) { answers.append($0) }
        try #require(window.attachedSheet == nil, "asked before the save finished")
        window.close()
        gate.signal()
        #expect(await eventually { !answers.isEmpty || window.attachedSheet != nil })
        #expect(answers == [false] && window.attachedSheet == nil && !window.isVisible)
    }

    /// The question's own Save button waits for a write too, and the window can close before it ends.
    @Test(arguments: [false, true])
    func aWindowThatClosesDuringItsOwnSaveIsNotAskedAgain(editsAgain: Bool) async throws {
        let (session, window, url) = try editedDocument()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            for sheet in window.sheets { window.endSheet(sheet) }
            window.close()
        }
        var answers: [Bool] = []
        DocumentActions.confirmClose(session, in: window) { answers.append($0) }
        try #require(asksToSave(window))
        // The document's own held export to the same file keeps its save waiting behind it.
        let document = session.committedDocument
        _ = DocumentActions.export(from: session, to: [url], format: .psd) {
            gate.wait()
            try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: url)
        }
        window.endSheet(try #require(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try #require(await eventually { session.isSaving && window.attachedSheet == nil })
        if editsAgain { session.newLayer() }
        window.close()
        gate.signal()
        #expect(await eventually { !answers.isEmpty || window.attachedSheet != nil })
        #expect(answers == [!editsAgain] && window.attachedSheet == nil)
        #expect(session.isDirty == editsAgain && !session.isSaving)
    }
}
