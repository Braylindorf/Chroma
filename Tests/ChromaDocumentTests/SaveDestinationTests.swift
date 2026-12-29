import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Synchronization
import Testing

/// Which file Save may write to: the one the window opened or saved last, and only while no one else has changed it.
@MainActor @Suite(.serialized) struct SaveDestinationTests {
    private let files = FileManager.default

    private func write(layers: Int, to url: URL) throws {
        let size = IntSize(width: 8, height: 8)
        let stack = (0..<layers).map { Layer.pixels("Layer \($0)", buffer: PixelBuffer(width: 8, height: 8, fill: .black), at: .zero, format: .rgba8) }
        let document = Document(size: size, layers: stack)
        if url.pathExtension == "psd" {
            try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: url)
        } else {
            try DocumentIO.writeNative(document, to: url)
        }
    }

    @MainActor private final class Reply { var saved: Bool? }

    private func save(_ session: EditorSession) -> Reply {
        let reply = Reply()
        DocumentActions.save(session) { reply.saved = $0 }
        return reply
    }

    /// Save As, after the panel accepted `url`.
    private func saveAs(_ session: EditorSession, _ url: URL) async -> Bool {
        await withCheckedContinuation { reply in
            DocumentActions.write(session, to: url, format: SaveFormat(url: url)!, completion: { reply.resume(returning: $0) })
        }
    }

    /// Saves, and requires that it finishes without asking.
    private func saveQuietly(_ session: EditorSession, _ window: DocumentWindow, _ comment: Comment? = nil) async throws {
        let reply = save(session)
        try #require(await eventually { reply.saved != nil || window.question != nil })
        #expect(window.question == nil, comment)
        #expect(reply.saved == true && !session.isDirty, comment)
    }

    // MARK: Moved, missing, replaced and changed files

    enum BeforeClose: CaseIterable { case deleted, renamed, unchanged }

    @Test(arguments: BeforeClose.allCases, [false, true])
    func closingAnUneditedDocument(_ change: BeforeClose, quits: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "Picture.chroma")
            try write(layers: 2, to: file)
            let app = AppModel(), session = try app.open(file), window = DocumentWindow(session)
            defer { window.close() }
            switch change {
            case .deleted: try files.removeItem(at: file)
            case .renamed: try files.moveItem(at: file, to: folder.appending(path: "Renamed.chroma"))
            case .unchanged: break
            }
            try #require(!session.isDirty)
            if quits {
                let quit = QuitRequest()
                let decision = quit.ask(app)
                if decision == .terminateLater { try #require(await eventually { !quit.replies.isEmpty }) }
                let allowsQuit = decision == .terminateLater ? quit.replies == [true] : decision == .terminateNow
                #expect(allowsQuit == (change != .deleted))
                #expect(quit.reviewed == (change == .deleted ? [[session.id]] : []))
            } else {
                window.window.performClose(nil)
                try #require(await eventually { window.question != nil || window.closes > 0 })
                if change == .deleted {
                    try #require(window.asksToSave && window.closes == 0)
                    #expect(window.question?.contains("moved or deleted") == true)
                    window.answer(.alertSecondButtonReturn)
                    #expect(await eventually { window.question == nil })
                    #expect(window.closes == 0 && !files.fileExists(atPath: file.path))
                } else {
                    #expect(window.closes == 1 && window.question == nil)
                }
            }
            #expect(session.isDirty == (change == .deleted))
        }
    }

    @Test func saveWhileClosingRecreatesTheMissingFileWithApproval() async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "Picture.psd")
            try write(layers: 2, to: file)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            try #require(session.canSaveInPlace && !session.isDirty)
            await knowsContents(session)
            try files.removeItem(at: file)
            window.window.performClose(nil)
            try #require(await eventually { window.question != nil || window.closes > 0 })
            try #require(window.asksToSave && window.closes == 0 && session.fileIsMissing)
            window.answer(.alertFirstButtonReturn)
            try #require(await eventually { window.question?.contains("is no longer in") == true })
            #expect(!files.fileExists(atPath: file.path))
            window.answer(.alertSecondButtonReturn)
            try #require(await eventually { window.closes == 1 })
            #expect(!session.isDirty && !session.fileIsMissing)
            #expect(try layerCount(file) == 2)
        }
    }

    @Test func quitWarnsAboutAMissingFileAlongsideAnotherDocumentsEdits() async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), file = folder.appending(path: "Missing.chroma")
            try write(layers: 2, to: file)
            let missing = try app.open(file), edited = app.createDocument(.init(size: .init(width: 8, height: 8)))
            edited.newLayer()
            try files.removeItem(at: file)
            let quit = QuitRequest()
            quit.steps = [{ dirty, reply in
                let alert = ChromaAppDelegate.reviewAlert(dirty)
                #expect(alert.informativeText.contains("“Missing” was moved or deleted"))
                reply(true)
            }]
            #expect(quit.ask(app) == .terminateLater)
            #expect(await eventually { quit.replies == [true] })
            #expect(quit.reviewed == [[missing.id, edited.id]])
        }
    }

    @Test func aStalledLookupCannotHoldUpOtherWindowsOrReportADeletionLater() async throws {
        try await withSaveFolder { folder in
            let app = AppModel(), gate = WorkerGate()
            let release = Task {
                try await Task.sleep(for: .seconds(5))
                gate.open()
            }
            defer { release.cancel(); gate.open() }
            let slow = folder.appending(path: "Slow.chroma"), deleted = folder.appending(path: "Deleted.chroma")
            try write(layers: 1, to: slow)
            try write(layers: 1, to: deleted)
            let first = try app.open(slow), second = try app.open(deleted)
            let saved = folder.appending(path: "Saved.chroma")
            try write(layers: 1, to: saved)
            let third = try app.open(saved)
            let checks = app.sessions.compactMap { DocumentActions.ClosingFile($0) }
            third.markSaved(to: saved)
            await DocumentActions.ClosingFile.check(checks) { url, _ in
                if url == slow { return gate.hold { true } }
                return true
            }
            #expect(!gate.hasEnded && !first.isDirty && second.isDirty && !third.isDirty)
            gate.open()
            #expect(await eventually { gate.hasEnded })
            #expect(!first.isDirty)
        }
    }

    @Test(arguments: ["chroma", "psd"], [false, true])
    func saveFollowsAFileThatWasRenamed(ext: String, folderMoves: Bool) async throws {
        try await withSaveFolder { folder in
            let home = folder.appending(path: "Home"), away = folder.appending(path: "Away")
            try files.createDirectory(at: home, withIntermediateDirectories: true)
            let old = home.appending(path: "A." + ext)
            let new = folderMoves ? away.appending(path: "A." + ext) : home.appending(path: "B." + ext)
            try write(layers: 2, to: old)
            let session = try AppModel().open(old), window = DocumentWindow(session)
            defer { window.close() }
            try #require(session.canSaveInPlace)
            try files.moveItem(at: folderMoves ? home : old, to: folderMoves ? away : new)
            session.newLayer()
            session.newLayer()
            // The second save is asked for while the first is still following the file.
            let first = save(session)
            try await saveQuietly(session, window)
            #expect(first.saved == true)
            #expect(!files.fileExists(atPath: old.path), "the old name was recreated")
            #expect(try layerCount(new) == 4)
            #expect(session.fileURL == new && session.displayName == new.deletingPathExtension().lastPathComponent)
            session.newLayer()
            try await saveQuietly(session, window)
            #expect(try layerCount(new) == 5 && !files.fileExists(atPath: old.path))
        }
    }

    /// On most disks the old spelling still finds the file, and a save under it would put the old name back.
    @Test func saveKeepsANameThatChangedOnlyItsCase() async throws {
        try await withSaveFolder { folder in
            guard try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false else { return }
            let old = folder.appending(path: "Picture.psd"), new = folder.appending(path: "picture.psd")
            try write(layers: 1, to: old)
            let session = try AppModel().open(old), window = DocumentWindow(session)
            defer { window.close() }
            try files.moveItem(at: old, to: new)
            session.newLayer()
            try await saveQuietly(session, window)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == ["picture.psd"])
            #expect(try layerCount(new) == 2 && session.displayName == "picture")
            // A change from outside is still noticed.
            try files.moveItem(at: new, to: old)
            try write(layers: 3, to: old)
            session.newLayer()
            let reply = save(session)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(try layerCount(old) == 3)
        }
    }

    enum Outside: CaseIterable {
        case deleted, movedToAnotherType, renamedAndReplaced, replaced, editedInPlace
    }

    @Test(arguments: Outside.allCases, ["chroma", "psd"])
    func saveAsksBeforeRecreatingOrOverwriting(_ outside: Outside, ext: String) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A." + ext), moved = folder.appending(path: "B." + ext)
            try write(layers: 2, to: file)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            switch outside {
            case .deleted: try files.removeItem(at: file)
            case .movedToAnotherType: try files.moveItem(at: file, to: folder.appending(path: "A.backup"))
            case .renamedAndReplaced:
                try files.moveItem(at: file, to: moved)
                try write(layers: 3, to: file)
            case .replaced: try write(layers: 3, to: file)
            case .editedInPlace:
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([0]))
                try handle.close()
            }
            @MainActor func contents() throws -> [String: Data] {
                var contents: [String: Data] = [:]
                for name in try files.contentsOfDirectory(atPath: folder.path) {
                    contents[name] = try Data(contentsOf: folder.appending(path: name))
                }
                return contents
            }
            let before = try contents()
            session.newLayer()
            session.newLayer()
            let cancelled = save(session)
            try #require(await eventually { window.question != nil || cancelled.saved != nil })
            try #require(cancelled.saved == nil, "saved without asking")
            #expect(window.question?.contains("“\(file.lastPathComponent)”") == true)
            #expect(try contents() == before)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { cancelled.saved != nil })
            #expect(cancelled.saved == false && session.isDirty && !session.isSaving)
            #expect(session.fileURL == file)
            #expect(try contents() == before)

            // Asked again, the person can still write it there.
            let accepted = save(session)
            try #require(await eventually { window.question != nil })
            window.answer(.alertSecondButtonReturn)
            try #require(await eventually { accepted.saved != nil })
            #expect(accepted.saved == true && !session.isDirty && window.question == nil)
            #expect(try layerCount(file) == 4)
            if outside == .renamedAndReplaced { #expect(try Data(contentsOf: moved) == before[moved.lastPathComponent]) }
            session.newLayer()
            try await saveQuietly(session, window, "asked again after its own save")
        }
    }

    // MARK: Changes while a save waits or writes

    /// Waits until the window knows its file's contents, which it reads in the background.
    private func knowsContents(_ session: EditorSession) async {
        #expect(await session.fileRecord?.contents?.value != nil)
    }

    private var title: Layer {
        Layer(name: "Title", content: .text(TextContent(string: "Title"), rendered: RasterContent(format: .rgba8)))
    }

    /// The window that took the file is gone by then, so nothing but the file itself says that it changed hands.
    @Test func aSaveBehindThePSDWarningKnowsWhichFileItWasAskedToReplace() async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.psd")
            try write(layers: 1, to: file)
            let app = AppModel(), first = try app.open(file)
            let second = app.createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(first)
            defer { window.close() }
            second.newLayer()
            second.newLayer()
            let reply = Reply()
            first.perform("Type") { $0.insert(title, above: nil) }
            var decide: ((PSDSaveWarning.Choice) -> Void)?
            DocumentActions.save(first, confirm: { _, _, _, answer in decide = answer }, completion: { reply.saved = $0 })
            try #require(decide != nil, "the document has nothing to warn about")
            #expect(await saveAs(second, file))
            app.close(second)
            decide?(.savePSD)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil, "overwrote the other document without asking")
            #expect(try layerCount(file) == 3)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(reply.saved == false && first.isDirty)
            #expect(try layerCount(file) == 3)
        }
    }

    enum Command: CaseIterable { case save, saveAs, saveAsNewName, export }
    enum Change: CaseIterable { case replaces, deletes, editsAndRestoresTheDate }

    /// Another program changes the file after the save compared it, before the new version takes its place.
    @Test(arguments: Command.allCases, Change.allCases)
    func aChangeWhileTheFileIsEncodedIsNotOverwritten(_ command: Command, _ change: Change) async throws {
        guard command != .saveAsNewName || change == .replaces else { return }
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.psd"), outside = folder.appending(path: "Outside")
            let deletes = change == .deletes, date = Date(timeIntervalSince1970: 1_700_000_000)
            if change == .replaces {
                try write(layers: 3, to: folder.appending(path: "B.psd"))
                try files.moveItem(at: folder.appending(path: "B.psd"), to: outside)
            }
            var theirs = try? Data(contentsOf: outside)
            if command != .saveAsNewName {
                try write(layers: 1, to: file)
                try files.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            }
            if change == .editsAndRestoresTheDate {
                var edited = try Data(contentsOf: file)
                edited[edited.count - 1] ^= 1
                theirs = edited
            }
            let session = command == .save ? try AppModel().open(file) : AppModel().createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(session)
            defer { window.close() }
            if command == .save { await knowsContents(session) }
            session.newLayer()
            let edit = change == .editsAndRestoresTheDate ? theirs : nil, isEdited = Mutex(false)
            let encode: @Sendable (Document) throws -> Void = { document in
                if deletes { unlink(file.path) } else { rename(outside.path, file.path) }
                if let edit, isEdited.withLock({ defer { $0 = true }; return !$0 }) {
                    try edit.write(to: file)
                    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
                }
                try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: file)
            }
            let reply = Reply()
            if command == .export {
                let document = session.committedDocument
                let export = DocumentActions.export(from: session, to: [file], format: .psd) { try encode(document) }
                Task { if case .success = await export.value { reply.saved = true } else { reply.saved = false } }
            } else {
                DocumentActions.write(session, to: file, format: .psd, inPlace: command == .save,
                                      writer: { document, _, _ in try encode(document) }) { reply.saved = $0 }
            }
            try #require(await eventually { window.question != nil || reply.saved != nil })
            try #require(reply.saved == nil, "replaced the other program's version without asking")
            #expect(window.question?.contains(deletes ? "“A.psd” is no longer" : "“A.psd” was changed") == true)
            #expect((try? Data(contentsOf: file)) == theirs)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == (deletes ? [] : ["A.psd"]))
            window.answer(command == .export ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            // A deletion comes with every attempt here, but by now nothing is there to be deleted.
            try #require(await eventually { reply.saved != nil })
            #expect(reply.saved == true && window.question == nil)
            #expect(try layerCount(file) == session.document.layers.count)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == ["A.psd"])
        }
    }

    /// The name was free when the person accepted the panel, so they were never asked about what is there a moment later.
    /// A batch asks once about the files that are there, and records them before it does.
    @Test(arguments: [false, true])
    func aFileThatAppearsAfterThePanelIsNotOverwritten(exports: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.psd"), reply = Reply()
            let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8))), window = DocumentWindow(session)
            defer { window.close() }
            if exports {
                let chosen = [FileRecord(file)], document = session.committedDocument
                try write(layers: 3, to: file)
                let export = DocumentActions.export(from: session, to: [file], replacing: chosen, format: .psd) {
                    try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: file)
                }
                Task { if case .success = await export.value { reply.saved = true } else { reply.saved = false } }
            } else {
                DocumentActions.write(session, to: file, format: .psd, confirm: { _, _, _, _ in }) { reply.saved = $0 }
                try write(layers: 3, to: file)
            }
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil && window.question?.contains("“A.psd” was changed") == true)
            window.answer(exports ? .alertSecondButtonReturn : .alertThirdButtonReturn)
            #expect(await eventually { reply.saved == false })
            #expect(try layerCount(file) == 3)
        }
    }

    /// Sync tools and backups set dates. Only other contents are a version that Save could lose.
    @Test(arguments: ["chroma", "psd"])
    func onlyOtherContentsAreAChange(ext: String) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A." + ext)
            try write(layers: 1, to: file)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            for round in 1...2 {
                await knowsContents(session)
                try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(-round * 3600))], ofItemAtPath: file.path)
                session.newLayer()
                try await saveQuietly(session, window, "asked about a new date in round \(round)")
                #expect(try layerCount(file) == 1 + round)
            }
            // The same contents in a new file, as a sync tool restores them.
            await knowsContents(session)
            try Data(contentsOf: file).write(to: file, options: .atomic)
            session.newLayer()
            try await saveQuietly(session, window, "asked about a restored copy")
        }
    }

    /// As many bytes, but not the same ones. Some tools also restore the date of a file they edited.
    @Test(arguments: ["chroma", "psd"], [false, true])
    func anEditOfTheSameSizeIsNoticed(ext: String, keepsDate: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A." + ext), date = Date(timeIntervalSince1970: 1_700_000_000)
            try write(layers: 1, to: file)
            try files.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            await knowsContents(session)
            var other = try Data(contentsOf: file)
            other[other.count - 1] ^= 1
            try other.write(to: file)
            if keepsDate { try files.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
            session.newLayer()
            let reply = save(session)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil)
            window.answer(.alertThirdButtonReturn)
            #expect(await eventually { reply.saved == false })
            #expect(try Data(contentsOf: file) == other)
        }
    }

    @Test func aNewerRecordEndsTheReadOfTheOldFile() async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.psd"), session = AppModel().createDocument(.init(size: .init(width: 8, height: 8)))
            try write(layers: 1, to: file)
            let first = FileRecord(file).rememberingContents(at: file)
            session.setFile(file, record: first)
            session.setFile(file, record: first.moved(to: nil))
            #expect(first.contents?.isCancelled == false)
            session.setFile(file, record: FileRecord(file).rememberingContents(at: file))
            #expect(first.contents?.isCancelled == true && session.fileRecord?.contents?.isCancelled == false)
        }
    }

    /// Following the other name would leave the name the window shows without its file.
    @Test func saveDoesNotFollowTheOtherNameOfAHardLink() async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.chroma"), other = folder.appending(path: "C.chroma")
            try write(layers: 2, to: file)
            try files.linkItem(at: file, to: other)
            let untouched = try Data(contentsOf: other)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            try files.removeItem(at: file)
            session.newLayer()
            let reply = save(session)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(try Data(contentsOf: other) == untouched)
        }
    }

    @Test(arguments: ["chroma", "psd"])
    func ownSavesAndMetadataAreNotOutsideChanges(ext: String) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A." + ext)
            try write(layers: 2, to: file)
            let session = try await AppModel().openInBackground(file), window = DocumentWindow(session)
            defer { window.close() }
            for round in 1...3 {
                session.newLayer()
                try await saveQuietly(session, window)
                #expect(try layerCount(file) == 2 + round)
                var tags = Array("bplist00".utf8)
                try #require(setxattr(file.path, "com.apple.metadata:_kMDItemUserTags", &tags, tags.count, 0, 0) == 0)
                try files.setAttributes([.posixPermissions: 0o600 + round], ofItemAtPath: file.path)
            }
        }
    }

    /// The history still has the state that was in the file, but the file doesn't.
    @Test(arguments: ["chroma", "psd", "png"], [false, true])
    func undoAfterExportingOverTheOpenFileLeavesItUnsaved(ext: String, renamed: Bool) async throws {
        try await withSaveFolder { folder in
            let opened = folder.appending(path: "A." + ext), file = renamed ? folder.appending(path: "B." + ext) : opened, format: ExportFormat = ["psd": .psd, "png": .png][ext] ?? .chroma
            let size = IntSize(width: 8, height: 8)
            let document = Document(size: size, layers: [.pixels("Black", buffer: PixelBuffer(width: 8, height: 8, fill: .black), format: .rgba8),
                                                         .pixels("White", buffer: PixelBuffer(width: 8, height: 8, fill: .white), format: .rgba8)])
            try DocumentActions.exportDocument(document, format: format, options: .init(), to: opened)
            let session = try AppModel().open(opened), window = DocumentWindow(session)
            defer { window.close() }
            if renamed { try files.moveItem(at: opened, to: file) }
            try #require(!session.isDirty)
            session.perform("Delete") { _ = $0.layers.removeLast() }
            session.newLayer()
            let edited = session.committedDocument
            try await DocumentActions.export(from: session, to: [file], format: format) {
                try DocumentActions.exportDocument(edited, format: format, options: .init(), to: file)
            }.value.get()
            session.undo()
            session.undo()
            #expect(session.history.currentIndex == 0 && session.isDirty)
            window.window.performClose(nil)
            #expect(await eventually { window.asksToSave || window.closes > 0 })
            #expect(window.asksToSave, "closed the only copy of the deleted layer")
            window.answer(.alertSecondButtonReturn)
            #expect(await eventually { window.question == nil })
            guard session.canSaveInPlace else { return }
            try await saveQuietly(session, window)
            #expect(try layerCount(file) == 2)
        }
    }

    @Test func openingAMovedFileFindsItsWindow() async throws {
        try await withSaveFolder { folder in
            let old = folder.appending(path: "A.chroma"), new = folder.appending(path: "B.chroma")
            try write(layers: 1, to: old)
            let app = AppModel(), session = try app.open(old)
            try files.moveItem(at: old, to: new)
            #expect(try app.open(new) === session)
            #expect(try await app.openInBackground(new) === session)
            #expect(app.sessions.count == 1 && session.fileURL == new && session.displayName == "B")
        }
    }

    // MARK: One owner

    /// The window whose file another one replaced keeps its document, unsaved and without a file.
    private func expectDetached(_ session: EditorSession, _ window: DocumentWindow) async throws {
        #expect(session.isDirty && !session.canSaveInPlace && session.fileURL == nil)
        window.window.performClose(nil)
        #expect(await eventually { window.asksToSave || window.closes > 0 })
        #expect(window.asksToSave, "closed without asking")
        window.answer(.alertSecondButtonReturn)
    }

    @Test(arguments: ["chroma", "psd"], [false, true])
    func saveAsOverAnOpenFileDetachesTheOtherWindow(ext: String, throughALink: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "Picture." + ext), link = folder.appending(path: "Link." + ext)
            let app = AppModel(), spec = NewDocumentSpec(size: .init(width: 8, height: 8))
            let first = app.createDocument(spec), second = app.createDocument(spec)
            let windows = [DocumentWindow(first), DocumentWindow(second)]
            defer { windows.forEach { $0.close() } }
            #expect(await saveAs(first, file))
            try files.createSymbolicLink(at: link, withDestinationURL: file)
            second.newLayer()
            #expect(await saveAs(second, throughALink ? link : file))
            #expect(second.fileURL == file && !second.isDirty)
            #expect(first.document.layers.count == 1)
            try await expectDetached(first, windows[0])
            #expect(try app.open(file) === second)
            second.newLayer()
            try await saveQuietly(second, windows[1])
            #expect(try layerCount(file) == 3)
        }
    }

    /// The first window's Save was asked for before it lost the file, so it asks instead of overwriting.
    /// Without that window, only the file itself says that it changed hands.
    @Test(arguments: [false, true], [false, true])
    func aQueuedSaveAsksAfterAnotherWindowTookItsFile(replaces: Bool, otherCloses: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "Picture.chroma")
            try write(layers: 1, to: file)
            let app = AppModel(), first = try app.open(file)
            let second = app.createDocument(.init(size: .init(width: 8, height: 8)))
            let windows = [DocumentWindow(first), DocumentWindow(second)]
            defer { windows.forEach { $0.close() } }
            second.newLayer()
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            DocumentActions.write(second, to: file, format: .chroma, writer: { document, _, target in
                gate.wait()
                try DocumentIO.writeNative(document, to: target)
            }, completion: nil)
            first.newLayer()
            first.newLayer()
            let reply = save(first)
            if otherCloses { app.close(second) }
            gate.signal()
            try #require(await eventually { windows[0].question != nil || reply.saved != nil })
            try #require(reply.saved == nil, "overwrote the other window's file without asking")
            #expect(try layerCount(file) == 2)
            windows[0].answer(replaces ? .alertSecondButtonReturn : .alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(reply.saved == replaces)
            #expect(try layerCount(file) == (replaces ? 3 : 2))
            guard !otherCloses else { return }
            let owner = replaces ? first : second
            #expect(app.sessions.filter(\.canSaveInPlace).map(\.id) == [owner.id])
            #expect(!owner.isDirty && owner.fileURL == file)
            try await expectDetached(replaces ? second : first, windows[replaces ? 1 : 0])
        }
    }

    /// Two windows chose one name while neither had written there yet. The second panel said nothing about the first
    /// window's version, which can be the only copy once that window closes.
    @Test(arguments: [false, true], [false, true])
    func aPanelDoesNotApproveWhatAnotherWindowSavesThereLater(exports: Bool, occupied: Bool) async throws {
        for replaces in [false, true] {
            try await withSaveFolder { folder in
                let file = folder.appending(path: "Untitled.psd"), gate = WorkerGate()
                let app = AppModel(), spec = NewDocumentSpec(size: .init(width: 8, height: 8))
                let first = app.createDocument(spec), second = app.createDocument(spec)
                let windows = [DocumentWindow(first), DocumentWindow(second)]
                defer {
                    gate.open()
                    windows.forEach { $0.close() }
                }
                if occupied { try write(layers: 1, to: file) }
                first.newLayer()
                first.newLayer()
                second.newLayer()
                let earlier = Reply(), later = Reply()
                DocumentActions.write(first, to: file, format: .psd, writer: { document, _, target in
                    try gate.hold { try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target) }
                }) { earlier.saved = $0 }
                if exports {
                    let document = second.committedDocument
                    let export = DocumentActions.export(from: second, to: [file], format: .psd) {
                        try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: file)
                    }
                    Task { if case .success = await export.value { later.saved = true } else { later.saved = false } }
                } else {
                    DocumentActions.write(second, to: file, format: .psd) { later.saved = $0 }
                }
                if !replaces { windows[0].window.performClose(nil) }
                gate.open()
                try #require(await eventually { windows[1].question != nil || later.saved != nil })
                try #require(later.saved == nil, "replaced the other window's version without asking")
                #expect(windows[1].question?.contains("“Untitled.psd” was changed") == true)
                #expect(earlier.saved == true && !first.isDirty)
                #expect(try layerCount(file) == 3)
                // Close waits for an export over the window's file, but not for another window's save.
                if !replaces && !exports {
                    #expect(await eventually(within: 10) { windows[0].closes == 1 })
                    app.close(first)
                }
                #expect(windows[0].question == nil)
                let replace: NSApplication.ModalResponse = exports ? .alertFirstButtonReturn : .alertSecondButtonReturn
                let cancel: NSApplication.ModalResponse = exports ? .alertSecondButtonReturn : .alertThirdButtonReturn
                windows[1].answer(replaces ? replace : cancel)
                try #require(await eventually { later.saved != nil })
                #expect(later.saved == replaces && windows[1].question == nil)
                #expect(try layerCount(file) == (replaces ? 2 : 3))
                #expect(second.isDirty == (exports || !replaces))
                guard replaces else {
                    #expect(await eventually(within: 10) { windows[0].closes == 1 })
                    return
                }
                if exports { #expect(first.isDirty && first.fileURL == file) } else { try await expectDetached(first, windows[0]) }
            }
        }
    }

    enum OldName: CaseIterable { case free, reopenedUnderTheNewOne, takenByAnotherFile }

    /// The window's file has a new name, so whatever is saved under the old one is another file.
    @Test(arguments: OldName.allCases)
    func savingUnderTheOldNameLeavesTheWindowOfARenamedFileAlone(_ name: OldName) async throws {
        try await withSaveFolder { folder in
            let old = folder.appending(path: "A.psd"), new = folder.appending(path: "Renamed.psd")
            try write(layers: 1, to: old)
            let app = AppModel(), first = try app.open(old), window = DocumentWindow(first)
            defer { window.close() }
            try files.moveItem(at: old, to: new)
            switch name {
            case .free: break
            case .reopenedUnderTheNewOne: #expect(try app.open(new) === first)
            case .takenByAnotherFile: try write(layers: 5, to: old)
            }
            let second = app.createDocument(.init(size: .init(width: 8, height: 8)))
            second.newLayer()
            #expect(await saveAs(second, old))
            #expect(first.fileURL == new && !first.isDirty && first.canSaveInPlace)
            #expect(second.fileURL == old && !second.isDirty)
            first.newLayer()
            first.newLayer()
            try await saveQuietly(first, window)
            #expect(try layerCount(new) == 3 && layerCount(old) == 2)
        }
    }

    /// Nobody told the window about the new name, but it is its file that is gone.
    /// An export doesn't own its file, so that window keeps it and asks.
    @Test(arguments: [false, true], [false, true])
    func replacingAFileReachesTheWindowThatSavesThere(exports: Bool, renamed: Bool) async throws {
        try await withSaveFolder { folder in
            let old = folder.appending(path: "A.psd"), new = renamed ? folder.appending(path: "Renamed.psd") : old
            try write(layers: 1, to: old)
            let app = AppModel(), first = try app.open(old), window = DocumentWindow(first)
            defer { window.close() }
            if renamed { try files.moveItem(at: old, to: new) }
            let second = app.createDocument(.init(size: .init(width: 8, height: 8)))
            second.newLayer()
            if exports {
                let document = second.committedDocument
                try await DocumentActions.export(from: second, to: [new], format: .psd) {
                    try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: new)
                }.value.get()
                #expect(first.isDirty && first.fileURL != nil && second.fileURL == nil)
                let reply = save(first)
                try #require(await eventually { window.question != nil || reply.saved != nil })
                #expect(reply.saved == nil)
                window.answer(.alertThirdButtonReturn)
                #expect(await eventually { reply.saved == false })
                #expect(try files.contentsOfDirectory(atPath: folder.path) == [new.lastPathComponent])
            } else {
                #expect(await saveAs(second, new))
                try await expectDetached(first, window)
            }
            #expect(try layerCount(new) == 2)
        }
    }

    @Test func hardLinksAndImportsKeepTheirWindows() async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "Picture.psd"), other = folder.appending(path: "Other.psd")
            try write(layers: 1, to: file)
            try files.linkItem(at: file, to: other)
            let app = AppModel(), linked = try app.open(other)
            // Two pages of one file, as the page chooser opens them. Neither can save over it.
            let pages = (0..<2).map { _ in app.presentOpened(Document(size: .init(width: 8, height: 8)), from: file, canSaveInPlace: false) }
            let writer = app.createDocument(.init(size: .init(width: 8, height: 8)))
            writer.newLayer()
            #expect(await saveAs(writer, file))
            #expect(pages.allSatisfy { $0.fileURL == file && !$0.isDirty && !$0.canSaveInPlace })
            #expect(linked.fileURL == other && !linked.isDirty && linked.canSaveInPlace)
            #expect(try layerCount(other) == 1 && layerCount(file) == 2)
            #expect(try app.open(file) === writer, "a page opened from the file is not the document saved there")
        }
    }
}
