import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Quit looks again at every document before it goes on, and never waits for good.
@MainActor @Suite(.serialized) struct QuitReviewTests {
    private func document(_ app: AppModel) -> EditorSession { app.createDocument(.init(size: .init(width: 8, height: 8))) }

    private func place(_ title: String = "Place", in session: EditorSession, after gate: WorkerGate) {
        session.runImageTransfer(title) { document in
            gate.hold {
                var result = document
                result.insert(Layer.pixels("Placed", buffer: PixelBuffer(width: 2, height: 2, fill: .black), format: .rgba8), above: nil)
                return (result, nil)
            }
        }
    }

    private func export(_ session: EditorSession, to url: URL, after gate: WorkerGate? = nil, fails: Bool = false) {
        let document = session.committedDocument, format: ExportFormat = url.pathExtension == "png" ? .png : .psd
        let write: @Sendable () throws -> Void = {
            if fails { throw IOError.writeFailed("the disk is full") }
            try DocumentActions.exportDocument(document, format: format, options: .init(), to: url)
        }
        let export = DocumentActions.export(from: session, to: [url], format: format) { try gate.map { try $0.hold(write) } ?? write() }
        // What Quick Export does with the result.
        Task {
            guard case .failure(let error) = await export.value, !(error is DocumentActions.WriteCancelled) else { return }
            ShellAlerts.show(error, title: "Couldn't export", in: SessionWindows.shared.window(for: session))
        }
    }

    private func save(_ session: EditorSession, to url: URL, after gate: WorkerGate) {
        DocumentActions.write(session, to: url, format: .psd, writer: { document, _, target in
            try gate.hold { try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target) }
        }, completion: nil)
    }

    // MARK: Documents edited during the question

    /// Saving the edited document takes the file of a window that had nothing to save.
    @Test func aWindowThatLosesItsFileDuringTheQuestionIsReviewed() async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "A.psd")
            let edited = document(app)
            try DocumentActions.exportDocument(edited.document, format: .psd, options: .init(), to: file)
            let clean = try app.open(file)
            edited.newLayer()
            let quit = QuitRequest()
            quit.steps = [{ dirty, finish in
                DocumentActions.write(dirty[0], to: file, format: .psd, completion: finish)
            }]
            #expect(quit.ask(app) == .terminateLater)
            #expect(await eventually { !quit.replies.isEmpty })
            #expect(clean.isDirty)
            #expect(quit.reviewed == [[edited.id], [clean.id]] && quit.replies == [false])
        }
    }

    /// A document that the person chose to discard comes up again only when it changed since.
    @Test(arguments: [false, true])
    func anEditThatArrivesDuringTheQuestionIsReviewed(discardedChanges: Bool) async throws {
        let app = AppModel(), discarded = document(app), clean = document(app)
        discarded.newLayer()
        let gate = WorkerGate()
        defer { gate.open() }
        let quit = QuitRequest()
        quit.steps = [{ _, finish in
            self.place(in: clean, after: gate)
            finish(true)
            if discardedChanges { discarded.newLayer() }
            gate.open()
        }]
        #expect(quit.ask(app) == .terminateLater)
        #expect(await eventually { !quit.replies.isEmpty })
        #expect(await eventually { clean.isDirty })
        #expect(quit.reviewed == [[discarded.id], discardedChanges ? [discarded.id, clean.id] : [clean.id]])
        #expect(quit.replies == [false])
    }

    /// Don't Save is an answer about the document as it was when the question came up.
    @Test func anEditDuringTheQuestionToCloseIsAskedAboutAgain() async throws {
        let session = document(AppModel()), window = DocumentWindow(session)
        defer { window.close() }
        session.newLayer()
        var closing: [Bool] = []
        DocumentActions.confirmClose(session, in: window.window) { closing.append($0) }
        try #require(window.asksToSave)
        session.newLayer()
        window.answer(.alertThirdButtonReturn)
        #expect(await eventually { window.asksToSave || !closing.isEmpty })
        #expect(closing.isEmpty)
        window.answer(.alertThirdButtonReturn)
        #expect(await eventually { closing == [true] })
    }

    // MARK: Writes that don't end

    enum Window: CaseIterable { case free, closed, showsAnotherSheet }

    /// The question about a write, as a sheet on its window or, without one, in a window of its own. Without a window it looks
    /// through those of every test that runs at the same time, so the name has to be one that no other test uses.
    private func question(_ window: DocumentWindow?, about name: String) -> NSWindow? { question(window, saying: "“\(name)” is still being") }

    private func question(_ window: DocumentWindow?, saying text: String) -> NSWindow? {
        func texts(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts) }
        let candidates = window.map { [$0.window.attachedSheet].compactMap(\.self) } ?? NSApplication.shared.windows
        return candidates.first { $0.isVisible && $0.contentView.map(texts)?.contains { $0.contains(text) } == true }
    }

    private func press(_ title: String, in question: NSWindow?) {
        func buttons(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        question?.contentView.map(buttons)?.first { $0.title == title }?.performClick(nil)
    }

    /// The export never ends here, as one to a server that stopped responding.
    @Test(arguments: Window.allCases)
    func aStuckExportCanBeStopped(_ state: Window) async throws {
        try await withSaveFolder { folder in
            let name = "Stuck Export.psd", app = AppModel(), session = document(app), file = folder.appending(path: name)
            let owner = state == .closed ? nil : DocumentWindow(session), gate = WorkerGate()
            defer { gate.open(); owner?.close() }
            // The Export dialog stays on its window until the export ends.
            let dialog = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            dialog.isReleasedWhenClosed = false
            if state == .showsAnotherSheet { owner?.window.beginSheet(dialog, completionHandler: { _ in }) }
            let window = state == .free ? owner : nil
            export(session, to: file)
            #expect(await eventually { !DocumentActions.hasPendingWrites(in: app) })
            let old = try Data(contentsOf: file)
            session.newLayer()
            export(session, to: file, after: gate)
            try #require(await eventually { gate.hasStarted })
            session.markSavedAtCurrentState()
            let quit = QuitRequest()
            #expect(quit.ask(app) == .terminateLater)
            try #require(await eventually(within: 10) { question(window, about: name) != nil }, "waits without a way out")
            press("Cancel", in: question(window, about: name))
            #expect(await eventually { quit.replies == [false] })
            #expect(question(window, about: name) == nil && DocumentActions.hasPendingWrites(in: app))

            #expect(quit.ask(app) == .terminateLater)
            try #require(await eventually { question(window, about: name) != nil })
            press("Stop", in: question(window, about: name))
            #expect(await eventually { quit.replies == [false, true] })
            #expect(!DocumentActions.hasPendingWrites(in: app) && question(window, about: name) == nil)
            #expect(try Data(contentsOf: file) == old)

            // Another export doesn't wait for it, and what it still writes arrives nowhere.
            session.newLayer()
            export(session, to: file)
            #expect(await eventually { !DocumentActions.hasPendingWrites(in: app) })
            #expect(try layerCount(file) == 3)
            gate.open()
            #expect(await eventually { gate.hasEnded })
            #expect(try layerCount(file) == 3)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
        }
    }

    /// Stopped or not, the document of a save that never ends stays unsaved until the person decides about it.
    @Test(arguments: [false, true])
    func aStuckSaveCanBeStopped(quits: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), session = document(app), file = folder.appending(path: "A.psd")
            let window = DocumentWindow(session), gate = WorkerGate()
            defer { gate.open(); window.close() }
            session.newLayer()
            save(session, to: file, after: gate)
            // Stop can cancel a queued write before it ever enters the worker we check below.
            try #require(await eventually { gate.hasStarted })
            let quit = QuitRequest()
            if quits { #expect(quit.ask(app) == .terminateLater) } else { window.window.performClose(nil) }
            try #require(await eventually(within: 10) { question(window, about: "A.psd") != nil }, "waits without a way out")
            press("Stop", in: question(window, about: "A.psd"))
            if quits {
                #expect(await eventually { quit.replies == [false] })
                #expect(quit.reviewed == [[session.id]])
            } else {
                #expect(await eventually { window.asksToSave })
                window.answer(.alertThirdButtonReturn)
                #expect(await eventually { window.closes == 1 })
            }
            #expect(session.isDirty && !session.isSaving)
            gate.open()
            #expect(await eventually { gate.hasEnded })
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    /// What the save itself has to say comes as a sheet too. Over the question it could only hold up the main thread.
    @Test(arguments: [false, true])
    func theQuestionMakesRoomForTheSaveItself(fails: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), session = document(app), file = folder.appending(path: "A.psd")
            let window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
            defer { gate.signal(); window.close() }
            session.newLayer()
            DocumentActions.write(session, to: file, format: .psd, writer: { document, _, target in
                gate.wait()
                if fails { throw IOError.writeFailed("the disk is full") }
                try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target)
            }, completion: nil)
            var closing: [Bool] = []
            DocumentActions.confirmClose(session, in: window.window) { closing.append($0) }
            try #require(await eventually { question(window, about: "A.psd") != nil })
            if !fails { try Data("theirs".utf8).write(to: file) }
            // An alert that holds the main thread would hold this test as well.
            var isModal = false
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard NSApp.modalWindow != nil else { return }
                    isModal = true
                    NSApp.abortModal()
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            gate.signal()
            let expected = fails ? "the disk is full" : "was changed outside this window"
            #expect(await eventually(within: 10) { isModal || window.question?.contains(expected) == true })
            #expect(!isModal)
            guard !isModal else { return }
            window.answer(fails ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            if !fails {
                // The file is encoded once more, and the way out is back meanwhile.
                #expect(await eventually(within: 10) { question(window, about: "A.psd") != nil })
                gate.signal()
            }
            #expect(await eventually { window.asksToSave || closing == [true] })
            #expect(window.asksToSave == fails)
            window.answer(.alertSecondButtonReturn)
            #expect(await eventually { closing == [!fails] })
        }
    }

    /// Save, chosen when closing, waits here behind an export that never ends.
    @Test(arguments: [false, true])
    func aSaveChosenWhenClosingCanBeStopped(cancels: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "A.psd"), other = document(app)
            try DocumentActions.exportDocument(other.document, format: .psd, options: .init(), to: file)
            let session = try app.open(file), window = DocumentWindow(session), gate = WorkerGate()
            defer { gate.open(); window.close() }
            session.newLayer()
            var closing: [Bool] = []
            DocumentActions.confirmClose(session, in: window.window) { closing.append($0) }
            try #require(await eventually { window.asksToSave })
            session.undo()
            export(session, to: file, after: gate)
            session.redo()
            window.answer(.alertFirstButtonReturn)
            try #require(await eventually(within: 10) { question(window, about: "A.psd") != nil }, "waits without a way out")
            press(cancels ? "Cancel" : "Stop", in: question(window, about: "A.psd"))
            #expect(await eventually { closing == [false] })
            #expect(session.isDirty && window.closes == 0 && session.isSaving == cancels)
            gate.open()
            #expect(await eventually { !DocumentActions.hasPendingWrites(in: app) })
            #expect(try layerCount(file) == (cancels ? 2 : 1))
            #expect(closing == [false] && window.question == nil)
        }
    }

    /// Holds a replacement that took place until the writer may report it.
    private struct HeldReport: ReplacementPolicy {
        let policy: any ReplacementPolicy, gate: WorkerGate
        func replacement(at destination: URL) -> Replacement? { policy.replacement(at: destination) }
        func didReplace(_ destination: URL, with file: stat) { gate.hold { policy.didReplace(destination, with: file) } }
    }

    /// The new version is on the disk already when the person stops the save. Windows go by what is there, also when it
    /// is reported only later.
    @Test(arguments: [false, true], [false, true])
    func whatIsSavedAfterStopFollowsTheDisk(takesAnotherWindowsFile: Bool, isLate: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "A.psd"), gate = WorkerGate()
            try DocumentActions.exportDocument(document(AppModel()).document, format: .psd, options: .init(), to: file)
            let owner = try app.open(file), writer = takesAnotherWindowsFile ? document(app) : owner
            let window = DocumentWindow(writer)
            defer { gate.open(); window.close() }
            writer.newLayer()
            DocumentActions.write(writer, to: file, format: .psd, writer: { document, _, target in
                func write() throws { try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target) }
                guard isLate, let policy = DocumentIO.replacementPolicy else {
                    try write()
                    return gate.hold {}
                }
                try DocumentIO.$replacementPolicy.withValue(HeldReport(policy: policy, gate: gate), operation: write)
            }, completion: nil)
            try #require(await eventually { (try? layerCount(file)) == 2 })
            if !takesAnotherWindowsFile { writer.undo() }
            let quit = QuitRequest()
            #expect(quit.ask(app) == .terminateLater)
            try #require(await eventually { question(window, about: "A.psd") != nil })
            press("Stop", in: question(window, about: "A.psd"))
            #expect(await eventually { quit.replies == [false] })
            #expect(owner.isDirty, "the window's version isn't on the disk anymore")
            #expect(writer.isSaving == false)

            gate.open()
            #expect(await eventually(within: 10) { gate.hasEnded && writer.fileURL == file && (owner === writer || owner.fileURL == nil) })
            if !takesAnotherWindowsFile {
                #expect(owner.isDirty)
                owner.redo()
            }
            #expect(await eventually(within: 10) { !writer.isDirty }, "the version on the disk is this one")
            #expect(try layerCount(file) == 2)
        }
    }

    /// Holds a replacement that was granted until the writer may go on, as a server does that stopped responding.
    private struct HeldGrant: ReplacementPolicy {
        let policy: any ReplacementPolicy, gate: WorkerGate, isGranted: WorkerGate
        func replacement(at destination: URL) -> Replacement? {
            let answer = policy.replacement(at: destination)
            isGranted.open()
            isGranted.hold {}
            return gate.hold { answer }
        }
        func didReplace(_ destination: URL, with file: stat) { policy.didReplace(destination, with: file) }
    }

    /// Nobody can take back a replacement that is underway. Only a later save to the same file waits for it, also when
    /// the window that asked for it is gone.
    @Test(arguments: [false, true])
    func aStoppedSaveCannotLandOnALaterOne(closesTheWindow: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "A.psd"), two = document(AppModel())
            two.newLayer()
            try DocumentActions.exportDocument(two.document, format: .psd, options: .init(), to: file)
            var session = try app.open(file), window = DocumentWindow(session)
            let gate = WorkerGate(), isGranted = WorkerGate()
            defer { gate.open(); window.close() }
            session.perform("Delete") { _ = $0.layers.removeLast() }
            DocumentActions.write(session, to: file, format: .psd, inPlace: true, writer: { document, _, target in
                let policy = HeldGrant(policy: try #require(DocumentIO.replacementPolicy), gate: gate, isGranted: isGranted)
                try DocumentIO.$replacementPolicy.withValue(policy) {
                    try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target)
                }
            }, completion: nil)
            try #require(await eventually { isGranted.hasEnded })
            window.window.performClose(nil)
            try #require(await eventually { question(window, about: "A.psd") != nil })
            #expect(window.question?.contains("unless it is being replaced already") == true)
            press("Stop", in: question(window, about: "A.psd"))
            try #require(await eventually { window.asksToSave })
            window.answer(closesTheWindow ? .alertThirdButtonReturn : .alertSecondButtonReturn)
            if closesTheWindow {
                #expect(await eventually { window.closes == 1 })
                app.close(session)
                window.close()
                session = try app.open(file)
                window = DocumentWindow(session)
            } else {
                session.undo()
            }
            #expect(!DocumentActions.hasPendingWrites(in: app))

            let other = document(app), elsewhere = folder.appending(path: "B.psd")
            var saved: Bool?, savedElsewhere: Bool?
            session.newLayer()
            DocumentActions.save(session) { saved = $0 }
            DocumentActions.write(other, to: elsewhere, format: .psd) { savedElsewhere = $0 }
            #expect(await eventually { savedElsewhere == true }, "another file waits as well")
            // The later save can be stopped too, and asked for again.
            window.window.performClose(nil)
            try #require(await eventually { saved != nil || question(window, about: "A.psd") != nil })
            #expect(try saved == nil && layerCount(file) == 2, "reported a save that the older one can still replace")
            press("Stop", in: question(window, about: "A.psd"))
            try #require(await eventually { window.asksToSave })
            #expect(saved == false)
            window.answer(.alertSecondButtonReturn)
            saved = nil
            DocumentActions.save(session) { saved = $0 }

            gate.open()
            try #require(await eventually { saved != nil || window.question != nil })
            if closesTheWindow {
                #expect(window.question?.contains("“A.psd” was changed") == true)
                window.answer(.alertSecondButtonReturn)
                try #require(await eventually { saved != nil })
            }
            #expect(saved == true && !session.isDirty && window.question == nil)
            #expect(try layerCount(file) == 3)
        }
    }

    /// The first of two saves can still change what is saved after the second one was stopped.
    @Test func stoppingTheLastSaveKeepsCloseWaitingForTheOneBefore() async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), session = document(app), window = DocumentWindow(session), file = folder.appending(path: "A.psd")
            let gate = WorkerGate()
            defer { gate.open(); window.close() }
            save(session, to: file, after: gate)
            session.newLayer()
            var second: Bool?
            DocumentActions.save(session) { second = $0 }
            session.markSavedAtCurrentState()
            window.window.performClose(nil)
            try #require(await eventually { question(window, about: "A.psd") != nil })
            press("Stop", in: question(window, about: "A.psd"))
            #expect(await eventually { second == false })
            #expect(window.closes == 0 && session.isSaving)
            gate.open()
            #expect(await eventually { window.asksToSave || window.closes > 0 })
            #expect(window.asksToSave, "closed the version that isn't on the disk")
            #expect(try layerCount(file) == 1)
        }
    }

    /// The window holds the only copy of the picture once the export replaced it. An export to another file changes nothing.
    @Test(arguments: [false, true])
    func closeWaitsForAnExportOverItsOwnFile(exportsElsewhere: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "Picture.png")
            try DocumentActions.exportDocument(document(AppModel()).document, format: .png, options: .init(), to: file)
            let session = try app.open(file), window = DocumentWindow(session), gate = WorkerGate()
            defer { gate.open(); window.close() }
            session.newLayer()
            export(session, to: exportsElsewhere ? folder.appending(path: "Other.png") : file, after: gate)
            session.undo()
            try #require(!session.isDirty)
            window.window.performClose(nil)
            if exportsElsewhere {
                #expect(await eventually { window.closes == 1 }, "waited for an unrelated export")
            } else {
                #expect(window.closes == 0)
            }
            gate.open()
            #expect(await eventually { !DocumentActions.hasPendingWrites(in: app) })
            #expect(await eventually { window.asksToSave != exportsElsewhere })
            #expect(session.isDirty != exportsElsewhere)
        }
    }

    /// The Export dialog stays on the window until its export ends, and Quit waits for the edit before the export.
    @Test func aStuckEditBehindTheExportDialogCanBeStopped() async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), session = document(app), window = DocumentWindow(session), edit = WorkerGate(), write = WorkerGate()
            let dialog = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            dialog.isReleasedWhenClosed = false
            defer { edit.open(); write.open(); window.close() }
            window.window.beginSheet(dialog, completionHandler: { _ in })
            place("Place Behind Dialog", in: session, after: edit)
            export(session, to: folder.appending(path: "Behind Dialog.psd"), after: write)
            session.markSavedAtCurrentState()
            let quit = QuitRequest()
            #expect(quit.ask(app) == .terminateLater)
            for (title, text) in [("Place", "“Place Behind Dialog” is still running"), ("Export", "“Behind Dialog.psd” is still being")] {
                try #require(await eventually(within: 10) { question(nil, saying: text) != nil }, "\(title) waits without a way out")
                press("Stop", in: question(nil, saying: text))
            }
            #expect(await eventually { quit.replies == [true] })
            #expect(window.window.sheets == [dialog])
        }
    }

    /// The file the person expects would be missing, and nothing would have said so.
    @Test(arguments: [false, true])
    func anExportThatFailsCallsQuitOff(whileQuitWaitsForAnEdit: Bool) async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), session = document(app), other = document(app), window = DocumentWindow(session)
            let edit = WorkerGate(), write = WorkerGate()
            defer { edit.open(); write.open(); window.close() }
            if whileQuitWaitsForAnEdit { place(in: other, after: edit) }
            export(session, to: folder.appending(path: "Copy.psd"), after: write, fails: true)
            let quit = QuitRequest()
            #expect(quit.ask(app) == .terminateLater)
            write.open()
            #expect(await eventually { window.question?.contains("the disk is full") == true })
            edit.open()
            #expect(await eventually { !quit.replies.isEmpty })
            #expect(quit.replies == [false] && quit.reviewed.isEmpty)
            window.answer(.alertFirstButtonReturn)
            // Seen once, it doesn't hold up the next Quit.
            if !whileQuitWaitsForAnEdit { #expect(quit.ask(app) == .terminateNow) }
        }
    }
}
