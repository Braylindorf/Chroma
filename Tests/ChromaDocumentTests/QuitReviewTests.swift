import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Quit looks again at every document before it goes on.
@MainActor @Suite(.serialized) struct QuitReviewTests {
    @MainActor private final class Quit {
        var replies: [Bool] = []
        var reviewed: [[UUID]] = []
        /// What the person does at each review. Without one left, they cancel.
        var steps: [([EditorSession], @escaping (Bool) -> Void) -> Void] = []
        let delegate = ChromaAppDelegate()

        func ask(_ app: AppModel) -> NSApplication.TerminateReply {
            delegate.terminationDecision(sessions: { app.sessions }, review: { dirty, finish in
                self.reviewed.append(dirty.map(\.id))
                guard !self.steps.isEmpty else { return .terminateCancel }
                self.steps.removeFirst()(dirty, finish)
                return .terminateLater
            }, reply: { self.replies.append($0) })
        }
    }

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let made = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        try await body(DocumentFile(made).url)
    }

    private func document(_ app: AppModel) -> EditorSession { app.createDocument(.init(size: .init(width: 8, height: 8))) }

    private func layers(_ url: URL) throws -> Int { try DocumentIO.read(from: url).layers.count }

    private func place(in session: EditorSession, after gate: DispatchSemaphore) {
        session.runImageTransfer("Place") { document in
            gate.wait()
            var result = document
            result.insert(Layer.pixels("Placed", buffer: PixelBuffer(width: 2, height: 2, fill: .black), format: .rgba8), above: nil)
            return (result, nil)
        }
    }

    // MARK: Documents edited during the question

    /// Saving the edited document takes the file of a window that had nothing to save.
    @Test func aWindowThatLosesItsFileDuringTheQuestionIsReviewed() async throws {
        try await withFolder { folder in
            let app = AppModel(), file = folder.appending(path: "A.psd")
            let edited = document(app)
            try DocumentActions.exportDocument(edited.document, format: .psd, options: .init(), to: file)
            let clean = try app.open(file)
            edited.newLayer()
            let quit = Quit()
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
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let quit = Quit()
        quit.steps = [{ _, finish in
            self.place(in: clean, after: gate)
            finish(true)
            if discardedChanges { discarded.newLayer() }
            gate.signal()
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
}
