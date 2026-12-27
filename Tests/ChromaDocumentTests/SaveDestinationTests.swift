import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Which file Save may write to: the one the window opened or saved last, and only while no one else has changed it.
@MainActor @Suite(.serialized) struct SaveDestinationTests {
    private let files = FileManager.default

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let made = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: made) }
        try await body(DocumentFile(made).url)
    }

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

    private func layers(_ url: URL) throws -> Int { try DocumentIO.read(from: url).layers.count }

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

    @Test(arguments: ["chroma", "psd"], [false, true])
    func saveFollowsAFileThatWasRenamed(ext: String, folderMoves: Bool) async throws {
        try await withFolder { folder in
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
            #expect(try layers(new) == 4)
            #expect(session.fileURL == new && session.displayName == new.deletingPathExtension().lastPathComponent)
            session.newLayer()
            try await saveQuietly(session, window)
            #expect(try layers(new) == 5 && !files.fileExists(atPath: old.path))
        }
    }

    /// On most disks the old spelling still finds the file, and a save under it would put the old name back.
    @Test func saveKeepsANameThatChangedOnlyItsCase() async throws {
        try await withFolder { folder in
            guard try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false else { return }
            let old = folder.appending(path: "Picture.psd"), new = folder.appending(path: "picture.psd")
            try write(layers: 1, to: old)
            let session = try AppModel().open(old), window = DocumentWindow(session)
            defer { window.close() }
            try files.moveItem(at: old, to: new)
            session.newLayer()
            try await saveQuietly(session, window)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == ["picture.psd"])
            #expect(try layers(new) == 2 && session.displayName == "picture")
            // A change from outside is still noticed.
            try files.moveItem(at: new, to: old)
            try write(layers: 3, to: old)
            session.newLayer()
            let reply = save(session)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(try layers(old) == 3)
        }
    }

    enum Outside: CaseIterable {
        case deleted, movedToAnotherType, renamedAndReplaced, replaced, editedInPlace
    }

    @Test(arguments: Outside.allCases, ["chroma", "psd"])
    func saveAsksBeforeRecreatingOrOverwriting(_ outside: Outside, ext: String) async throws {
        try await withFolder { folder in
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
            #expect(try layers(file) == 4)
            if outside == .renamedAndReplaced { #expect(try Data(contentsOf: moved) == before[moved.lastPathComponent]) }
            session.newLayer()
            try await saveQuietly(session, window, "asked again after its own save")
        }
    }

    /// Following the other name would leave the name the window shows without its file.
    @Test func saveDoesNotFollowTheOtherNameOfAHardLink() async throws {
        try await withFolder { folder in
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
        try await withFolder { folder in
            let file = folder.appending(path: "A." + ext)
            try write(layers: 2, to: file)
            let session = try await AppModel().openInBackground(file), window = DocumentWindow(session)
            defer { window.close() }
            for round in 1...3 {
                session.newLayer()
                try await saveQuietly(session, window)
                #expect(try layers(file) == 2 + round)
                var tags = Array("bplist00".utf8)
                try #require(setxattr(file.path, "com.apple.metadata:_kMDItemUserTags", &tags, tags.count, 0, 0) == 0)
                try files.setAttributes([.posixPermissions: 0o600 + round], ofItemAtPath: file.path)
            }
        }
    }

    /// An export over the window's own file is the app's own write. It leaves the document unsaved.
    @Test(arguments: ["chroma", "psd"])
    func exportingOverTheOpenFileIsNotAnOutsideChange(ext: String) async throws {
        try await withFolder { folder in
            let file = folder.appending(path: "A." + ext)
            try write(layers: 1, to: file)
            let session = try AppModel().open(file), window = DocumentWindow(session)
            defer { window.close() }
            session.newLayer()
            let document = session.committedDocument, format: ExportFormat = ext == "psd" ? .psd : .chroma
            try await DocumentActions.export(from: session, to: [file], format: format) {
                try DocumentActions.exportDocument(document, format: format, options: .init(), to: file)
            }.value.get()
            #expect(session.isDirty)
            session.newLayer()
            try await saveQuietly(session, window)
            #expect(try layers(file) == 3)
        }
    }

    @Test func openingAMovedFileFindsItsWindow() async throws {
        try await withFolder { folder in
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
        try await withFolder { folder in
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
            #expect(try layers(file) == 3)
        }
    }

    /// The first window's Save was asked for before it lost the file, so it asks instead of overwriting.
    @Test(arguments: [false, true])
    func aQueuedSaveAsksAfterAnotherWindowTookItsFile(replaces: Bool) async throws {
        try await withFolder { folder in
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
            gate.signal()
            try #require(await eventually { windows[0].question != nil || reply.saved != nil })
            try #require(reply.saved == nil, "overwrote the other window's file without asking")
            #expect(try layers(file) == 2)
            windows[0].answer(replaces ? .alertSecondButtonReturn : .alertThirdButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(reply.saved == replaces)
            #expect(try layers(file) == (replaces ? 3 : 2))
            let owner = replaces ? first : second
            #expect(app.sessions.filter(\.canSaveInPlace).map(\.id) == [owner.id])
            #expect(!owner.isDirty && owner.fileURL == file)
            try await expectDetached(replaces ? second : first, windows[replaces ? 1 : 0])
        }
    }

    /// An export doesn't own its file, so the window that saves there keeps it and asks.
    @Test func exportingOverAnotherWindowsFileLeavesThatWindowUnsaved() async throws {
        try await withFolder { folder in
            let file = folder.appending(path: "Picture.psd")
            try write(layers: 1, to: file)
            let app = AppModel(), first = try app.open(file), window = DocumentWindow(first)
            defer { window.close() }
            let second = app.createDocument(.init(size: .init(width: 8, height: 8)))
            second.newLayer()
            let document = second.committedDocument
            try await DocumentActions.export(from: second, to: [file], format: .psd) {
                try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: file)
            }.value.get()
            #expect(first.isDirty && first.fileURL == file && second.fileURL == nil)
            let reply = save(first)
            try #require(await eventually { window.question != nil || reply.saved != nil })
            #expect(reply.saved == nil)
            #expect(try layers(file) == 2)
            window.answer(.alertSecondButtonReturn)
            try #require(await eventually { reply.saved != nil })
            #expect(try layers(file) == 1 && !first.isDirty)
        }
    }

    @Test func hardLinksAndImportsKeepTheirWindows() async throws {
        try await withFolder { folder in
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
            #expect(try layers(other) == 1 && layers(file) == 2)
            #expect(try app.open(file) === writer, "a page opened from the file is not the document saved there")
        }
    }
}
