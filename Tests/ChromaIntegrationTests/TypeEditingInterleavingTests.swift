import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// The Type tool and inline editor interleaved with other commands, through `EditorSession`.
/// `TypeHarness` stands in for the canvas: it opens an editor whenever `textEditingLayerID` changes
/// (ending the previous one with a commit, as `CanvasNSView.syncTextEditor` does) and forwards
/// document changes to the editor, as `CanvasNSView.documentChanged` does.
@MainActor
@Suite(.serialized) struct TypeEditingInterleavingTests {
    let app = AppModel()

    @MainActor final class TypeHarness {
        let session: EditorSession
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        private(set) var editor: InlineTextEditorController?
        /// Every document invalidation (nil = whole document).
        var invalidations: [IntRect?] = []

        init(_ session: EditorSession) {
            self.session = session
            session.viewSize = host.bounds.size
            session.onInvalidate = { [weak self] rect in
                self?.invalidations.append(rect)
                self?.editor?.documentDidChange()
            }
        }

        /// What the canvas does when `textEditingLayerID` changes.
        func sync() {
            let id = session.textEditingLayerID
            if let e = editor, e.layerID != id || e.isEnded {
                editor = nil
                e.end(commit: true)
            }
            if let id = session.textEditingLayerID, editor == nil {
                editor = InlineTextEditorController(session: session, layerID: id, hostView: host)
            }
        }

        func click(_ p: CGPoint) {
            let tool = session.tool(for: .text)
            tool.mouseDown(ToolEvent(location: p, viewLocation: p), session)
            sync()
            tool.mouseUp(ToolEvent(location: p, viewLocation: p), session)
            sync()
        }

        /// Types at the end of the text (a click puts the caret wherever it landed).
        func type(_ s: String) {
            editor?.move(.documentEnd, extend: false)
            for ch in s { editor?.insert(String(ch)) }
        }
    }

    func makeSession() -> EditorSession {
        app.openWindow = nil
        app.toolOptions.vector.fontSize = 40
        app.foregroundColor = .black
        let s = app.createDocument(NewDocumentSpec(name: "Type", size: IntSize(width: 400, height: 300)))
        s.selectTool(.text)
        return s
    }

    func text(_ s: EditorSession, _ id: LayerID, committed: Bool = false) -> TextContent? {
        let doc = committed ? s.committedDocument : s.document
        if case .text(let t, _)? = doc.layer(id)?.content { return t }
        return nil
    }

    var textLayers: (EditorSession) -> [Layer] {
        { s in s.document.allLayers.filter { if case .text = $0.content { true } else { false } } }
    }

    /// A committed text layer reading `string`, with the editor closed.
    func committedText(_ s: EditorSession, _ h: TypeHarness, _ string: String, at p: CGPoint = CGPoint(x: 40, y: 100)) throws -> LayerID {
        h.click(p)
        let id = try #require(s.textEditingLayerID)
        h.type(string)
        s.endTextEditing(commit: true)
        h.sync()
        #expect(text(s, id, committed: true)?.string == string)
        return id
    }

    @Test func inlineTextBlinksOnlyInTheKeyWindow() throws {
        final class TextWindow: NSWindow {
            var key = true
            override var isKeyWindow: Bool { key }
        }
        let session = makeSession()
        let h = TypeHarness(session)
        let window = TextWindow(contentRect: h.host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = h.host
        defer { session.endTextEditing(commit: false); window.close() }
        h.click(CGPoint(x: 40, y: 100))
        let view = try #require(h.editor?.view)
        let timer = try #require(view.blinkTimer)
        #expect(timer.isValid)
        window.key = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(!timer.isValid && view.blinkTimer == nil)
        h.type("A")
        #expect(view.blinkTimer == nil)
        window.key = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(view.blinkTimer?.isValid == true)
        view.removeFromSuperview()
        #expect(view.blinkTimer == nil)
    }

    @Test func pointTextCaretStaysInTheEditorAfterTrailingSpaces() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        h.type("Text       \nNext")
        let editor = try #require(h.editor)
        editor.setSelection(anchor: 11, head: 11)
        let caret = editor.layout.caret(at: editor.caretIndex)
        #expect(caret.top.x > editor.layout.frame.maxX)
        #expect(editor.view.bounds.contains(caret.top.applying(editor.view.localToView)))
        #expect(editor.view.bounds.contains(caret.bottom.applying(editor.view.localToView)))
        s.endTextEditing(commit: true)
    }

    /// Bug: typing in one text layer and clicking elsewhere inserted the new (empty) layer before the old
    /// edit committed, so "Type Layer" captured both, and leaving the new one empty recorded "Delete Layer".
    @Test func clickingElsewhereCommitsOnlyTheEditedLayer() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        let first = try #require(s.textEditingLayerID)
        h.type("Hello")
        h.click(CGPoint(x: 40, y: 220))
        let second = try #require(s.textEditingLayerID)
        #expect(second != first)
        #expect(s.committedDocument.layer(second) == nil, "the new layer must not be part of the first edit's step")
        #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])

        // Leaving the new layer empty drops it without a history step.
        s.endTextEditing(commit: true)
        h.sync()
        #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        #expect(textLayers(s).map(\.id) == [first])
        s.undo()
        #expect(textLayers(s).isEmpty)
    }

    /// Bug: the editor kept the text it opened with; a command run while it was open (here a canvas
    /// rotation) was undone for that layer by the next keystroke. Commands now commit the open edit first
    /// (type commits before a menu command), so the rotation is kept and nothing is written back.
    @Test func imageOperationWhileEditingCommitsTheTextFirst() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "Abc")
        h.click(CGPoint(x: 45, y: 90))
        #expect(s.textEditingLayerID == id)
        h.type("d")
        s.transformDocument("Rotate 90° Clockwise") { ImageOps.rotateCanvas($0, .clockwise90) }
        h.sync()
        #expect(s.textEditingLayerID == nil, "the command ended the edit")
        let rotated = try #require(text(s, id))
        #expect(rotated.string == "Abcd", "the typing was committed before the command")
        h.type("e")
        let after = try #require(text(s, id))
        #expect(after.string == "Abcd", "a keystroke after the edit ended changes nothing")
        #expect(after.transform == rotated.transform && after.origin == rotated.origin, "rotation kept")
        #expect(s.document.size == IntSize(width: 300, height: 400))
        #expect(Array(s.history.entries.map(\.name).suffix(2)) == ["Edit Type Layer", "Rotate 90° Clockwise"]
                || s.history.entries.last?.name == "Rotate 90° Clockwise")
    }

    /// Bug: cancelling (or committing an unchanged edit) restored the layer as it was when the editor
    /// opened, silently reverting a panel change made meanwhile and leaving it out of history.
    @Test func panelChangesWhileEditingSurviveCancelAndUnchangedCommit() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "Abc")
        for commit in [false, true] {
            h.click(CGPoint(x: 45, y: 90))
            #expect(s.textEditingLayerID == id)
            let opacity: Float = commit ? 0.25 : 0.5
            s.setOpacity(id, opacity, commit: true)
            s.renameLayer(id, commit ? "Renamed twice" : "Renamed")
            s.endTextEditing(commit: commit)
            h.sync()
            #expect(s.document.layer(id)?.opacity == opacity)
            #expect(s.document.layer(id)?.name == (commit ? "Renamed twice" : "Renamed"))
            #expect(s.committedDocument.layer(id)?.opacity == opacity)
            #expect(text(s, id)?.string == "Abc")
        }
    }

    /// Bug: a new layer that a command committed while it was being typed was still "new" to the editor,
    /// so Escape removed it without history while the history step kept it.
    @Test func newLayerCommittedMeanwhileIsRestoredNotDiscardedOnCancel() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        let id = try #require(s.textEditingLayerID)
        h.type("Hi")
        s.setOpacity(id, 0.5, commit: true)
        h.type("!")
        s.endTextEditing(commit: false)
        h.sync()
        #expect(s.document.layer(id) != nil)
        #expect(text(s, id)?.string == "Hi")
        #expect(text(s, id, committed: true)?.string == "Hi")
        #expect(s.document.layer(id)?.opacity == 0.5)
    }

    /// Undo while the editor is open (but not focused, so the menu reaches the session) cancels the edit,
    /// like other tools' pending state, instead of letting the next keystroke write stale text back.
    @Test func sessionUndoWhileEditingCancelsTheEdit() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "One")
        h.click(CGPoint(x: 45, y: 90))
        h.type(" two")
        #expect(s.activeTool.hasPendingState)
        s.undo()
        h.sync()
        #expect(s.textEditingLayerID == nil)
        #expect(text(s, id)?.string == "One")
        #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        s.undo()
        #expect(s.document.layer(id) == nil)
    }

    /// The Character panel edits the layer being typed: the change applies and typing continues in the same edit.
    @Test func characterPanelEditWhileTypingKeepsTheEditorOpen() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "Hi")
        h.click(CGPoint(x: 45, y: 90))
        guard var edited = text(s, id) else { Issue.record("no text"); return }
        edited.fontSize = 80
        s.updateText(id, edited, commit: nil)
        h.sync()
        #expect(s.textEditingLayerID == id, "the panel edit kept the editor open")
        h.type("!")
        #expect(text(s, id)?.string == "Hi!")
        #expect(text(s, id)?.fontSize == 80, "the keystroke kept the panel's font size")
    }

    /// A History-panel jump while the editor is open cancels the edit (like undo); the editor ends and never
    /// writes its stale text over the restored state.
    @Test func historyJumpWhileEditingCancelsTheEdit() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "One")
        h.click(CGPoint(x: 45, y: 90))
        h.type("X")
        guard var edited = text(s, id) else { Issue.record("no text"); return }
        edited.string = "Other"
        s.updateText(id, edited, commit: "Edit Type Layer")
        s.jumpToHistory(1)
        h.sync()
        #expect(s.textEditingLayerID == nil, "the jump ended the edit")
        #expect(text(s, id)?.string == "One")
        h.type("!")
        #expect(text(s, id)?.string == "One", "no stale write after the jump")
        #expect(s.committedDocument.layer(id) != nil)
    }

    /// Saving runs `commitPending`; with the editor open that now commits the typing (before, the saved
    /// file missed it because the Type tool reported no pending state).
    @Test func saveWhileEditingCommitsTheTyping() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        let id = try #require(s.textEditingLayerID)
        h.type("Draft")
        #expect(s.activeTool.hasPendingState)
        if s.activeTool.hasPendingState { s.activeTool.commitPending(s) }
        h.sync()
        #expect(text(s, id, committed: true)?.string == "Draft")
        #expect(s.textEditingLayerID == nil)
    }

    /// Deleting, locking or rasterizing the layer ends the editor; undoing the delete doesn't resurrect it.
    @Test func deletingLockingOrRasterizingTheLayerEndsTheEditor() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        let id = try committedText(s, h, "Abc")

        h.click(CGPoint(x: 45, y: 90))
        s.selectLayer(id)
        s.deleteSelectedLayers()
        #expect(h.editor?.isEnded == true)
        h.sync()
        #expect(s.textEditingLayerID == nil)
        #expect(s.document.layer(id) == nil)
        s.undo()
        #expect(text(s, id)?.string == "Abc")

        h.click(CGPoint(x: 45, y: 90))
        #expect(s.textEditingLayerID == id)
        h.type("d")
        s.setLocks(id, [.pixels])
        #expect(h.editor?.isEnded == true)
        h.sync()
        h.type("e")
        #expect(text(s, id)?.string == "Abcd")

        s.setLocks(id, [])
        h.click(CGPoint(x: 45, y: 90))
        #expect(s.textEditingLayerID == id)
        s.rasterizeLayer(id)
        #expect(h.editor?.isEnded == true)
        #expect(s.document.layer(id)?.kind == .pixels)
    }

    /// Bug: every keystroke invalidated the whole document (a full recomposite of every layer). Now only
    /// the tiles the text covers are redrawn.
    @Test func keystrokesRedrawOnlyTheText() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        h.invalidations.removeAll()
        h.type("Hello")
        #expect(h.invalidations.count == 5)
        // One or two of the text raster's tiles, not the document.
        #expect(h.invalidations.allSatisfy { $0 != nil && $0!.area <= 2 * Tile.size * Tile.size }, "\(h.invalidations)")
    }

    /// Switching tools commits the edit (the tool's deactivate), with one history step.
    @Test func switchingToolsCommitsTheEdit() throws {
        let s = makeSession()
        let h = TypeHarness(s)
        h.click(CGPoint(x: 40, y: 100))
        let id = try #require(s.textEditingLayerID)
        h.type("Tool")
        s.selectTool(.move)
        h.sync()
        #expect(text(s, id, committed: true)?.string == "Tool")
        #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
    }

    // MARK: Keys and mouse on the real view

    /// `TypeHarness` with its canvas stand-in in a window, so the editor's view gets events and focus as in the app.
    private func openWindow(_ body: (EditorSession, TypeHarness, NSWindow) throws -> Void) throws {
        _ = NSApplication.shared
        let s = makeSession()
        let h = TypeHarness(s)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.host)
        defer { window.close() }
        try body(s, h, window)
    }

    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
    private func escape() throws -> NSEvent { try key(53, "\u{1b}") }

    /// Drags a box handle by a distance in view points, with the events the view gets from a person.
    private func dragBox(_ editor: InlineTextEditorController, handle: Int, by d: CGSize, steps: Int = 4, releasing: Bool = true) throws {
        let view = editor.view, window = try #require(view.window)
        let start = view.convert(editor.boxHandlesInView[handle], to: nil)
        func send(_ type: NSEvent.EventType, _ t: CGFloat) throws {
            let e = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: start.x + d.width * t, y: start.y + d.height * t),
                                                    modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: view.mouseDown(with: e)
            case .leftMouseDragged: view.mouseDragged(with: e)
            default: view.mouseUp(with: e)
            }
        }
        try send(.leftMouseDown, 0)
        for i in 1...steps { try send(.leftMouseDragged, CGFloat(i) / CGFloat(steps)) }
        if releasing { try send(.leftMouseUp, 1) }
    }

    /// A paragraph text layer being edited.
    private func openParagraph(_ s: EditorSession, _ h: TypeHarness) throws -> LayerID {
        let tool = s.tool(for: .text)
        func event(_ p: CGPoint) -> ToolEvent { ToolEvent(location: p, viewLocation: p) }
        tool.mouseDown(event(CGPoint(x: 40, y: 40)), s)
        tool.mouseDragged(event(CGPoint(x: 240, y: 200)), s)
        tool.mouseUp(event(CGPoint(x: 240, y: 200)), s)
        h.sync()
        let id = try #require(s.textEditingLayerID)
        #expect(text(s, id)?.boxSize != nil)
        return id
    }

    @Test func escapeDropsANewLayerWithoutAHistoryStep() throws {
        try openWindow { s, h, _ in
            let active = s.document.activeLayerID
            h.click(CGPoint(x: 40, y: 100))
            let id = try #require(s.textEditingLayerID)
            h.type("Oops")
            h.editor?.view.keyDown(with: try escape())
            h.sync()
            #expect(s.textEditingLayerID == nil)
            #expect(s.document.layer(id) == nil && s.committedDocument.layer(id) == nil)
            #expect(s.document.activeLayerID == active)
            #expect(s.history.entries.map(\.name) == ["Open"])
        }
    }

    @Test func escapeReturnsAnExistingLayerToHowItWasCommitted() throws {
        try openWindow { s, h, _ in
            let id = try committedText(s, h, "One")
            let before = text(s, id), name = s.document.layer(id)?.name
            h.click(CGPoint(x: 45, y: 90))
            h.type(" two")
            h.editor?.view.cancelOperation(nil)   // ⌘. lands here
            h.sync()
            #expect(s.textEditingLayerID == nil)
            #expect(text(s, id) == before && text(s, id, committed: true) == before)
            #expect(s.document.layer(id)?.name == name)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        }
    }

    @Test func escapeKeepsACommandCommittedWhileTyping() throws {
        try openWindow { s, h, _ in
            let id = try committedText(s, h, "One")
            h.click(CGPoint(x: 45, y: 90))
            s.document.updateLayer(id) { $0.opacity = 0.5 }
            s.commit("Opacity")
            #expect(s.textEditingLayerID == id)
            h.type(" two")
            h.editor?.view.keyDown(with: try escape())
            h.sync()
            #expect(s.textEditingLayerID == nil)
            #expect(text(s, id)?.string == "One")
            #expect(s.document.layer(id)?.opacity == 0.5 && s.committedDocument.layer(id)?.opacity == 0.5)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer", "Opacity"])
        }
    }

    @Test func escapeWithABoxHandleHeldCancelsTheEdit() throws {
        try openWindow { s, h, _ in
            let id = try openParagraph(s, h)
            h.type("Box")
            s.endTextEditing(commit: true)
            h.sync()
            let before = text(s, id)
            h.click(CGPoint(x: 50, y: 50))
            let editor = try #require(h.editor)
            try dragBox(editor, handle: 4, by: CGSize(width: 60, height: -40), releasing: false)
            #expect(text(s, id)?.boxSize != before?.boxSize && !editor.overlayItems.isEmpty)
            editor.view.keyDown(with: try escape())
            h.sync()
            #expect(text(s, id) == before && s.textEditingLayerID == nil)
            #expect(editor.overlayItems.isEmpty && editor.snapFeedback == nil)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        }
    }

    /// The first Escape belongs to the input method; only the next one cancels the edit.
    @Test func escapeDuringCompositionEndsTheCompositionOnly() throws {
        try openWindow { s, h, _ in
            let id = try committedText(s, h, "One")
            h.click(CGPoint(x: 45, y: 90))
            h.type(" ")
            let view = try #require(h.editor?.view)
            view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(view.hasMarkedText() && text(s, id)?.string == "One か")
            view.keyDown(with: try escape())
            #expect(s.textEditingLayerID == id, "the edit goes on")
            #expect(!view.hasMarkedText())
            #expect(text(s, id)?.string == "One ")
            h.type("more")
            #expect(text(s, id)?.string == "One more")
            view.keyDown(with: try escape())
            h.sync()
            #expect(s.textEditingLayerID == nil)
            #expect(text(s, id)?.string == "One")
        }
    }

    @Test func returnAddsALineAndCommandReturnAndEnterCommit() throws {
        try openWindow { s, h, _ in
            for (paragraph, commandReturn) in [(false, true), (true, false)] {
                let steps = s.history.entries.count
                if paragraph { _ = try openParagraph(s, h) } else { h.click(CGPoint(x: 40, y: 240)) }
                let id = try #require(s.textEditingLayerID)
                h.type("a")
                let view = try #require(h.editor?.view)
                view.keyDown(with: try key(36, "\r"))
                h.type("b")
                #expect(text(s, id)?.string == "a\nb")
                if commandReturn {
                    #expect(view.performKeyEquivalent(with: try key(36, "\r", .command)))
                } else {
                    view.keyDown(with: try key(76, "\u{3}"))
                }
                h.sync()
                #expect(s.textEditingLayerID == nil)
                #expect(text(s, id, committed: true)?.string == "a\nb")
                #expect(s.history.entries.count == steps + 1)
            }
        }
    }

    // MARK: Undo inside the editor

    @Test func inlineUndoTakesBackTypingThenTheBoxDrag() throws {
        try openWindow { s, h, _ in
            let id = try openParagraph(s, h)
            h.type("Words that wrap in the box")
            let editor = try #require(h.editor), view = editor.view
            editor.setSelection(anchor: 5, head: 5)
            let typed = try #require(text(s, id))

            try dragBox(editor, handle: 4, by: CGSize(width: 60, height: -40))
            let resized = try #require(text(s, id))
            #expect(resized.boxSize != typed.boxSize && resized.string == typed.string)
            h.type("!?")
            #expect(text(s, id)?.string == typed.string + "!?")

            view.undo(nil)
            #expect(text(s, id) == resized, "the typing is one step")
            view.undo(nil)
            #expect(text(s, id) == typed, "the whole drag is one step")
            #expect(editor.selection == NSRange(location: 5, length: 0), "the caret is back where it was")
            view.redo(nil)
            #expect(text(s, id) == resized)
            view.redo(nil)
            #expect(text(s, id)?.string == typed.string + "!?")

            // A drag is a new edit: nothing is left to redo.
            view.undo(nil)
            #expect(editor.canRedo)
            try dragBox(editor, handle: 4, by: CGSize(width: -30, height: 0))
            #expect(!editor.canRedo)
            try dragBox(editor, handle: 4, by: CGSize(width: -30, height: 0))
            view.undo(nil); view.undo(nil)
            #expect(text(s, id) == resized, "two drags are two steps")

            view.undo(nil); view.undo(nil)
            #expect(text(s, id)?.string == "" && !editor.canUndo)
            #expect(s.history.entries.map(\.name) == ["Open"])
        }
    }

    /// The options bar's settings reach the editor through `typeStyleChanged`, as the canvas calls it.
    @Test func inlineUndoTakesBackSettingsFromTheOptionsBar() throws {
        try openWindow { s, h, _ in
            h.click(CGPoint(x: 40, y: 100))
            let id = try #require(s.textEditingLayerID)
            h.type("Type")
            let editor = try #require(h.editor)
            editor.selectAll()
            let typed = try #require(text(s, id))
            // One scrub of the size: several values, one step.
            for size in [50.0, 60, 72] { s.options.vector.fontSize = size; editor.typeStyleChanged() }
            let sized = try #require(text(s, id))
            #expect(sized.fontSize == 72)
            s.options.vector.textAlignment = .right
            editor.typeStyleChanged()
            #expect(text(s, id)?.alignment == .right)
            editor.view.undo(nil)
            #expect(text(s, id) == sized)
            editor.view.undo(nil)
            #expect(text(s, id) == typed)
            editor.view.redo(nil)
            #expect(text(s, id) == sized)
            h.type("!")
            #expect(text(s, id)?.string == "Type!" && text(s, id)?.fontSize == 72 && !editor.canRedo)
            s.endTextEditing(commit: true)
            h.sync()
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        }
    }

    /// The bar only passes on settings that change, so one left behind by Undo couldn't be chosen again.
    @Test func inlineUndoTakesTheOptionsBarBackToo() throws {
        try openWindow { s, h, _ in
            s.options.vector.autoFontSize = true
            s.app.foregroundColor = .black
            let font = s.options.vector.fontName, antialiased = s.options.vector.textAntialiased
            h.click(CGPoint(x: 40, y: 100))
            let id = try #require(s.textEditingLayerID), editor = try #require(h.editor)
            h.type("Type")
            editor.selectAll()
            let automatic = try #require(text(s, id)).fontSize
            @MainActor func set(_ change: () -> Void) { change(); editor.typeStyleChanged() }
            set { s.options.vector.fontSize = 72 }
            set { s.app.foregroundColor = RGBA(r: 1, g: 0, b: 0) }
            set { s.options.vector.textAlignment = .right }
            set { s.options.vector.textAntialiased = !antialiased }
            set { s.options.vector.fontName = "Courier-Bold" }
            editor.view.undo(nil)
            #expect(s.options.vector.fontName == font && s.options.vector.textAntialiased == !antialiased)
            editor.view.undo(nil)
            #expect(s.options.vector.textAntialiased == antialiased && s.options.vector.textAlignment == .right)
            editor.view.undo(nil)
            #expect(s.options.vector.textAlignment == .left && s.app.foregroundColor == RGBA(r: 1, g: 0, b: 0))
            editor.view.undo(nil)
            #expect(s.app.foregroundColor == .black && s.options.vector.fontSize == 72 && !s.options.vector.autoFontSize)
            editor.view.undo(nil)
            #expect(s.options.vector.autoFontSize && text(s, id)?.fontSize == automatic)
            // The canvas reports the changes Undo made to the bar, which are not new ones.
            editor.typeStyleChanged()
            #expect(editor.canRedo)
            editor.view.redo(nil)
            #expect(s.options.vector.fontSize == 72 && !s.options.vector.autoFontSize && text(s, id)?.fontSize == 72)
            editor.view.undo(nil)
            set { s.options.vector.fontSize = 72 }
            #expect(text(s, id)?.fontSize == 72, "the same size again")
            // Undoing the typing after it leaves the bar as it is.
            editor.setSelection(anchor: 4, head: 4)
            h.type("!")
            editor.view.undo(nil)
            #expect(text(s, id)?.string == "Type" && s.options.vector.fontSize == 72 && !s.options.vector.autoFontSize)
        }
    }

    /// A change made outside the editor isn't one of its steps: inline undo never takes it back.
    @Test func inlineUndoLeavesAChangeFromElsewhereAlone() throws {
        try openWindow { s, h, _ in
            let id = try committedText(s, h, "One")
            h.click(CGPoint(x: 45, y: 90))
            h.type(" two")
            guard var moved = text(s, id) else { Issue.record("no text"); return }
            moved.origin.x += 50
            s.updateText(id, moved, commit: "Move")
            h.type("!")
            h.editor?.view.undo(nil)
            h.editor?.view.undo(nil)
            #expect(text(s, id)?.origin == moved.origin)
            #expect(text(s, id)?.string == "One two")
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer", "Move"])
        }
    }
}
