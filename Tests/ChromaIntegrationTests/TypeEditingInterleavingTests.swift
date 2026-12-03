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
}
