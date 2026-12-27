import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Synchronization
import Testing

/// Closing and quitting while Place, Paste or a conversion is still on its worker.
@MainActor @Suite(.serialized) struct RunningEditTests {
    enum Edit: CaseIterable { case place, paste, convertProfile, convertMode }

    private let size = IntSize(width: 8, height: 8)

    private func session(size: IntSize? = nil) -> EditorSession {
        AppModel().createDocument(.init(size: size ?? self.size))
    }

    /// A Place whose worker waits for `gate`, as one that reads a slow disk does.
    private func place(in session: EditorSession, after gate: DispatchSemaphore, fails: Bool = false) {
        session.runImageTransfer("Place") { document in
            gate.wait()
            if fails { throw IOError.corrupt("the picture is damaged") }
            var result = document
            result.insert(Layer.pixels("Placed", buffer: PixelBuffer(width: 2, height: 2, fill: .black), format: .rgba8), above: nil)
            return (result, nil)
        }
    }

    @MainActor private final class Quit {
        var replies: [Bool] = []
        var reviewed: [[UUID]] = []

        /// Asks to quit, and answers a review with Cancel.
        func ask(_ sessions: [EditorSession], _ delegate: ChromaAppDelegate = ChromaAppDelegate()) -> NSApplication.TerminateReply {
            delegate.terminationDecision(sessions: { sessions }, review: { dirty, _ in
                self.reviewed.append(dirty.map(\.id))
                return .terminateCancel
            }, reply: { self.replies.append($0) })
        }
    }

    /// Each of the real commands, asked to quit before its worker can report back.
    @Test(arguments: Edit.allCases)
    func quitWaitsForTheEditAndReviewsIt(_ edit: Edit) async throws {
        // Enough tiles for Convert Mode to leave the main thread.
        let session = session(size: edit == .convertMode ? .init(width: 1024, height: 1024) : nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        switch edit {
        case .place:
            session.placeImage(Document(size: size, background: .black), named: "Placed", centeredAt: CGPoint(x: 4, y: 4))
        case .paste:
            let png = DocumentIO.encodePNG(PixelBuffer(width: 8, height: 8, fill: .black), workingProfile: .sRGB)
            board.setData(png, forType: .png)
            session.paste(from: board)
        case .convertProfile: session.convertRGBProfile(to: .displayP3, intent: .relativeColorimetric, compensateBlack: true)
        case .convertMode: session.convertMode(to: .rgb, depth: .thirtyTwo)
        }
        try #require(session.isConvertingMode && !session.isDirty)
        let quit = Quit()
        #expect(quit.ask([session]) == .terminateLater)
        #expect(await eventually { !quit.replies.isEmpty })
        #expect(quit.reviewed == [[session.id]] && quit.replies == [false])
        #expect(session.isDirty && session.history.currentIndex == 1)
    }

    /// A Cut that never reached the document would also leave the clipboard without the pixels.
    @Test func quitWaitsForACMYKCut() async throws {
        let session = AppModel().createDocument(.init(size: size, background: .black, colorMode: .cmyk))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        session.copyInks(merged: false, cut: true, to: board)
        try #require(session.isConvertingMode)
        let quit = Quit()
        #expect(quit.ask([session]) == .terminateLater)
        #expect(await eventually { !quit.replies.isEmpty })
        #expect(quit.reviewed == [[session.id]] && quit.replies == [false])
        #expect(board.data(forType: EditorSession.inkClipboardType) != nil)
    }

    @Test(arguments: [false, true])
    func closeAsksOnceTheEditArrives(saveIsPending: Bool) async throws {
        let session = session(), window = DocumentWindow(session)
        let gate = DispatchSemaphore(value: 0), written = DispatchSemaphore(value: 0)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer {
            gate.signal()
            written.signal()
            window.close()
            try? FileManager.default.removeItem(at: url)
        }
        place(in: session, after: gate)
        if saveIsPending {
            DocumentActions.write(session, to: url, format: .chroma, writer: { document, _, target in
                written.wait()
                try DocumentIO.writeNative(document, to: target)
            }, completion: nil)
        }
        window.window.performClose(nil)
        window.window.performClose(nil)
        try #require(window.closes == 0, "closed while the picture was being placed")
        gate.signal()
        #expect(await eventually { session.isDirty })
        written.signal()
        #expect(await eventually { window.asksToSave })
        #expect(session.document.layers.count == 2 && window.closes == 0)
        window.answer(.alertSecondButtonReturn)
        #expect(await eventually { window.question == nil })
        #expect(window.window.sheets.isEmpty && window.closes == 0, "asked twice")
    }

    @Test func anEditThatFailsLetsTheWindowClose() async throws {
        let session = session(), window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); window.close() }
        place(in: session, after: gate, fails: true)
        window.window.performClose(nil)
        try #require(window.closes == 0)
        gate.signal()
        #expect(await eventually { window.closes == 1 })
        #expect(window.question == nil && !session.isDirty)
    }

    /// The worker never answers here, as when a file is on a server that stopped responding.
    @Test(arguments: [false, true])
    func aStuckEditCanBeStopped(quits: Bool) async throws {
        let session = session(), window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); window.close() }
        place(in: session, after: gate)
        let quit = Quit(), delegate = ChromaAppDelegate()
        func ask() {
            if quits { #expect(quit.ask([session], delegate) == .terminateLater) } else { window.window.performClose(nil) }
        }
        ask()
        try #require(await eventually { window.question != nil })
        #expect(window.question?.contains("Place") == true && window.closes == 0)
        // Cancel keeps the document and the edit. Asking again meanwhile shares the question and its answer.
        var closing: [Bool] = []
        if !quits { DocumentActions.confirmClose(session, in: window.window) { closing.append($0) } }
        window.answer(.alertFirstButtonReturn)
        #expect(await eventually { quits ? quit.replies == [false] : closing == [false] })
        #expect(window.question == nil && window.window.sheets.isEmpty)
        #expect(session.isConvertingMode && window.closes == 0)

        ask()
        try #require(await eventually { window.question != nil })
        window.answer(.alertSecondButtonReturn)
        #expect(await eventually { quits ? quit.replies == [false, true] : window.closes == 1 })
        #expect(!session.isConvertingMode && !session.isDirty && quit.reviewed.isEmpty)

        // What the worker returns now belongs to nothing, even with another edit running.
        let next = DispatchSemaphore(value: 0)
        defer { next.signal() }
        place(in: session, after: next)
        gate.signal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(session.isConvertingMode && session.history.currentIndex == 0)
        next.signal()
        #expect(await eventually { session.history.currentIndex == 1 })
        #expect(session.document.layers.count == 2)
    }

    /// Without a window there is nowhere to ask, and the main thread stays free for the edit to arrive.
    @Test func quitWaitsForAnEditWithoutAWindow() async throws {
        let session = session(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        place(in: session, after: gate)
        let quit = Quit()
        #expect(quit.ask([session]) == .terminateLater)
        try await Task.sleep(for: .milliseconds(900))
        #expect(NSApp?.modalWindow == nil && quit.replies.isEmpty)
        gate.signal()
        #expect(await eventually { !quit.replies.isEmpty })
        #expect(quit.reviewed == [[session.id]] && quit.replies == [false])
    }

    @Test func theQuestionWaitsForAnotherSheet() async throws {
        let session = session(), window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); window.close() }
        let other = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        window.window.beginSheet(other, completionHandler: { _ in })
        place(in: session, after: gate)
        let quit = Quit()
        #expect(quit.ask([session]) == .terminateLater)
        try await Task.sleep(for: .milliseconds(900))
        #expect(window.window.sheets == [other])
        window.window.endSheet(other)
        #expect(await eventually { window.question?.contains("Place") == true })
        window.answer(.alertSecondButtonReturn)
        #expect(await eventually { quit.replies == [true] })
    }

    @Test func closeAndQuitShareOneQuestion() async throws {
        let session = session(), window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); window.close() }
        place(in: session, after: gate)
        let quit = Quit()
        window.window.performClose(nil)
        #expect(quit.ask([session]) == .terminateLater)
        try #require(await eventually { window.question != nil })
        window.answer(.alertFirstButtonReturn)
        #expect(await eventually { quit.replies == [false] })
        try await Task.sleep(for: .milliseconds(700))
        #expect(window.question == nil && window.closes == 0 && session.isConvertingMode)
    }

    @Test func theQuestionGoesAwayWhenTheEditFinishes() async throws {
        let session = session(), window = DocumentWindow(session), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); window.close() }
        place(in: session, after: gate)
        window.window.performClose(nil)
        try #require(await eventually { window.question != nil })
        try #require(!window.asksToSave)
        gate.signal()
        #expect(await eventually { window.asksToSave })
        #expect(window.closes == 0 && session.isDirty)
    }
}
