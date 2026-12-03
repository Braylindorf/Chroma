// CONTRACT with the shell's canvas view: the canvas creates one when
// `session.textEditingLayerID` becomes non-nil, calls `updateLayout()` whenever the viewport or view size
// changes, and `end(commit:)` when editing stops.
import AppKit
import ChromaCore
import ChromaTools

/// Edits a text layer in place on the canvas.
///
/// The layer is re-rendered into the document on every keystroke (`EditorSession.updateTextLive`), so the
/// canvas shows the true result (blend mode, opacity, effects). On top of it an `InlineTextView`
/// handles input (keys, IME, mouse) and draws only the caret, selection and IME underline, positioned
/// from the same `TextLayout` the renderer uses, so they line up with the glyphs at any zoom/rotation.
@MainActor
public final class InlineTextEditorController {
    public let layerID: LayerID

    private weak var session: EditorSession?
    private weak var hostView: NSView?
    let view: InlineTextView

    /// The layer didn't exist at the last commit (the Type tool just created it). Read from the session's
    /// *current* committed document, never a copy taken when editing began: a command committed while the
    /// editor is open (opacity, rename, a canvas rotation) must not be undone when the edit ends.
    var isNew: Bool { committedLayer == nil }
    private var committedLayer: Layer? { session?.committedDocument.layer(layerID) }
    private let fallbackActive: LayerID?
    /// The text when editing began; only used to tell whether the layer still carries its automatic name.
    private let originalText: TextContent
    private(set) var text: TextContent
    private(set) var layout: TextLayout
    private(set) var isEnded = false
    /// The options bar's type settings when last applied. Only settings changed while editing reach the text, so
    /// opening a layer set in another font keeps that font.
    private var appliedStyle: TypeStyle

    // MARK: Selection state (UTF-16)

    /// Fixed end of the selection; `head` is the end that moves with Shift+arrows / dragging.
    private(set) var anchor = 0
    private(set) var head = 0
    var selection: NSRange { NSRange(location: min(anchor, head), length: abs(head - anchor)) }
    /// Where the caret is (the moving end of the selection).
    var caretIndex: Int { head }
    /// IME composition range, if any.
    var markedRange: NSRange?
    /// Remembered x for consecutive up/down moves.
    private var goalX: CGFloat?

    // MARK: Undo (inside the editing session)

    private struct Snapshot { var string: String; var anchor: Int; var head: Int }
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var coalescingTyping = false

    // MARK: Paragraph box resizing

    /// Handle hit area around each box handle, in view points.
    static let handleSlop: CGFloat = 7
    private struct BoxResize { var handle: Int; var start: TextContent; var snapper: Snapper? }
    private var boxResize: BoxResize?
    /// Smart guides while a box handle is dragged (the canvas draws them).
    private(set) var snapFeedback: SnapFeedback?
    /// Extra overlay while resizing: the box's size.
    var overlayItems: [OverlayItem] {
        guard boxResize != nil, let size = text.boxSize else { return [] }
        return [.label("W: \(Int(size.width.rounded())) px  H: \(Int(size.height.rounded())) px", at: TextBoxGeometry.corners(of: text)[2])]
    }
    var isResizingBox: Bool { boxResize != nil }

    public init(session: EditorSession, layerID: LayerID, hostView: NSView) {
        self.layerID = layerID
        self.session = session
        self.hostView = hostView
        fallbackActive = session.committedDocument.activeLayerID
        var content = TextContent()
        let exists: Bool
        if case .text(let t, _)? = session.document.layer(layerID)?.content { content = t; exists = true } else { exists = false }
        if case .text(let t, _)? = session.committedDocument.layer(layerID)?.content { originalText = t } else { originalText = content }
        text = content
        layout = TextLayout(content)
        appliedStyle = TypeStyle(session)
        view = InlineTextView(frame: .zero)
        view.controller = self
        view.flippedHost = hostView.isFlipped
        let caret = TextEditingHints.takeCaretIndex(for: layerID) ?? layout.length
        anchor = clamp(caret, 0, layout.length)
        head = anchor
        guard exists else {
            isEnded = true
            if session.textEditingLayerID == layerID { session.textEditingLayerID = nil }
            return
        }
        Self.register(self, for: session)
        hostView.addSubview(view)
        updateLayout()
        view.window?.makeFirstResponder(view)
        view.restartBlink()
    }

    // MARK: Contract

    /// Repositions the editor over the canvas after zoom/pan/resize.
    public func updateLayout() {
        guard !isEnded, let session, let host = hostView else { return }
        let toHost = localToHost(session: session, host: host)
        let margin = CGFloat(max(text.fontSize, 1)) * 0.25
        var r = layout.frame
        if r.width < 1 { r.size.width = 1 }
        if let ink = layout.inkBounds { r = r.union(ink) }
        // Point text measures its frame without trailing spaces. Include caret and selection
        // positions in those spaces so they can be drawn and clicked after the visible glyphs.
        if text.boxSize == nil {
            for (index, line) in layout.lines.enumerated() {
                let start = layout.caretX(line.range.location, inLine: index)
                let end = layout.caretX(line.contentEnd, inLine: index)
                let lineBounds = CGRect(x: min(start, end), y: line.baseline - line.ascent,
                                        width: max(1, abs(end - start)), height: line.ascent + line.descent)
                r = r.union(lineBounds)
            }
        }
        r = r.insetBy(dx: -margin, dy: -margin)
        // Paragraph boxes keep their handles' hit areas inside the view, so the editor receives those drags.
        let outset: CGFloat = text.boxSize == nil ? 2 : 2 + Self.handleSlop
        let hostRect = r.applying(toHost).integral.insetBy(dx: -outset, dy: -outset)
        view.frame = hostRect
        view.localToView = toHost.concatenating(CGAffineTransform(translationX: -hostRect.minX, y: -hostRect.minY))
        view.zoom = session.viewport.zoom
        view.needsDisplay = true
        view.window?.invalidateCursorRects(for: view)
    }

    /// Ends editing; commits a history step when `commit` is true and the text changed.
    /// Empty text removes the layer (without a history step when the layer was new). Safe to call twice.
    public func end(commit: Bool) {
        guard !isEnded else { return }
        isEnded = true
        if let session { Self.unregister(self, for: session) }
        view.stopBlink()
        let wasFirstResponder = view.window?.firstResponder === view
        let window = view.window
        view.removeFromSuperview()
        view.controller = nil
        if wasFirstResponder, let host = hostView { window?.makeFirstResponder(host) }
        guard let session else { return }
        defer {
            if session.textEditingLayerID == layerID { session.textEditingLayerID = nil }
            session.invalidateOverlay()
        }
        guard let layer = session.document.layer(layerID), case .text(let current, _) = layer.content else { return }
        let id = layerID
        // Commands committed while the editor was open may have changed this layer (style, rotation…).
        text = current
        let committedLayer = committedLayer
        let isNew = committedLayer == nil
        let committedText: TextContent? = if case .text(let t, _)? = committedLayer?.content { t } else { nil }
        if !commit {
            if isNew { session.discardUncommittedLayer(id, fallbackActive: fallbackActive) }
            else if let c = committedLayer { session.restoreCommittedLayer(c) }
            return
        }
        if text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isNew {
                session.discardUncommittedLayer(id, fallbackActive: fallbackActive)
            } else {
                let fallback = fallbackActive
                session.perform("Delete Layer") { d in
                    d.removeLayer(id)
                    if d.activeLayerID == nil { d.setActiveLayer(fallback.flatMap { d.layer($0) != nil ? $0 : nil } ?? d.layers.last?.id) }
                }
            }
            return
        }
        // Layers named after their text follow it unless the user renamed them.
        let autoNames: Set<String> = ["Text", Self.autoName(for: originalText.string),
                                      Self.autoName(for: committedText?.string ?? "")]
        let newName = Self.autoName(for: text.string)
        if autoNames.contains(layer.name), layer.name != newName {
            session.document.updateLayer(id) { $0.name = newName }
        }
        if isNew {
            session.commit("Type Layer")
        } else if text != committedText || session.document.layer(id)?.name != committedLayer?.name {
            session.commit("Edit Type Layer")
        } else if let c = committedLayer {
            session.restoreCommittedLayer(c)   // unchanged: drop the re-rendered copy, no history step
        }
    }

    /// Commit from inside the editor (Escape, ⌘Return, Enter).
    func finish() { end(commit: true) }

    // MARK: Options bar

    /// The Type tool's settings in the options bar, with the size new text would get and the text color
    /// (the foreground color).
    private struct TypeStyle: Equatable {
        var fontName: String
        var fontSize: Double
        var alignment: TextAlignment
        var antialiased: Bool
        var color: RGBA

        init(_ session: EditorSession) {
            let o = session.options.vector
            fontName = o.fontName
            fontSize = TypeSizing.newTextSize(o, canvas: session.document.size)
            alignment = o.textAlignment
            antialiased = o.textAntialiased
            color = session.foregroundColor
        }
    }

    /// The canvas calls this when the tool options or the foreground color change. A setting changed in the
    /// options bar while editing applies to the text being edited; the edit's commit
    /// records it in the same history step as the typing.
    public func typeStyleChanged() {
        guard !isEnded, let session else { return }
        let old = appliedStyle, new = TypeStyle(session)
        appliedStyle = new
        guard new != old, syncWithDocument() else { return }
        var t = text
        if new.fontName != old.fontName { t.fontName = new.fontName }
        if new.fontSize != old.fontSize { t.fontSize = new.fontSize }
        if new.alignment != old.alignment { t.alignment = new.alignment }
        if new.antialiased != old.antialiased { t.antialiased = new.antialiased }
        if new.color != old.color { t.color = new.color }
        guard t != text else { return }
        text = t
        layout = TextLayout(t)
        anchor = clamp(anchor, 0, layout.length)
        head = clamp(head, 0, layout.length)
        goalX = nil
        coalescingTyping = false
        session.updateTextLive(layerID, text)
        updateLayout()
        session.invalidateOverlay()
    }

    // MARK: Keeping up with the document

    /// The canvas calls this after every document change. Something other than this editor may have
    /// changed the layer (undo, a panel, an image operation): adopt the document's version instead of
    /// writing the editor's stale copy back on the next keystroke.
    public func documentDidChange() { syncWithDocument() }

    /// Re-reads the edited layer. Ends editing when the layer is gone, no longer text, or locked.
    /// Returns whether editing continues.
    @discardableResult
    func syncWithDocument() -> Bool {
        guard !isEnded, let session else { return false }
        guard let layer = session.document.layer(layerID), case .text(let current, _) = layer.content else {
            end(commit: false)
            return false
        }
        if layer.locks.contains(.pixels) {
            end(commit: true)
            return false
        }
        guard current != text else { return true }
        if current.string != text.string {
            // The editor's own undo steps describe a string that no longer exists.
            undoStack.removeAll()
            redoStack.removeAll()
            markedRange = nil
            coalescingTyping = false
        }
        text = current
        layout = TextLayout(current)
        anchor = clamp(anchor, 0, layout.length)
        head = clamp(head, 0, layout.length)
        goalX = nil
        boxResize = nil
        snapFeedback = nil
        updateLayout()
        session.invalidateOverlay()
        return true
    }

    // MARK: Open editors

    private final class WeakEditor {
        weak var editor: InlineTextEditorController?
        init(_ editor: InlineTextEditorController) { self.editor = editor }
    }
    private static var editors: [ObjectIdentifier: WeakEditor] = [:]

    private static func register(_ editor: InlineTextEditorController, for session: EditorSession) {
        editors[ObjectIdentifier(session)] = WeakEditor(editor)
    }

    private static func unregister(_ editor: InlineTextEditorController, for session: EditorSession) {
        if editors[ObjectIdentifier(session)]?.editor === editor { editors[ObjectIdentifier(session)] = nil }
    }

    /// The editor currently open on `session`, if any.
    static func open(for session: EditorSession) -> InlineTextEditorController? {
        guard let editor = editors[ObjectIdentifier(session)]?.editor, !editor.isEnded, editor.session === session else { return nil }
        return editor
    }

    static func autoName(for string: String) -> String {
        let firstLine = string.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Text" }
        return trimmed.count > 40 ? String(trimmed.prefix(40)) : trimmed
    }

    // MARK: Geometry

    private func localToHost(session: EditorSession, host: NSView) -> CGAffineTransform {
        var t = layout.localToDocument.concatenating(session.viewport.transform(viewSize: host.bounds.size))
        if !host.isFlipped {
            t = t.concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: host.bounds.height))
        }
        return t
    }

    /// Box handles (BoxHandles order) in the editor view's coordinates; empty for point text.
    var boxHandlesInView: [CGPoint] {
        guard text.boxSize != nil else { return [] }
        let f = layout.frame
        let t = view.localToView
        let c: [CGPoint] = [CGPoint(x: f.minX, y: f.minY), CGPoint(x: f.maxX, y: f.minY),
                            CGPoint(x: f.maxX, y: f.maxY), CGPoint(x: f.minX, y: f.maxY)].map { $0.applying(t) }
        var out: [CGPoint] = []
        for i in 0..<4 {
            let n = c[(i + 1) % 4]
            out.append(c[i])
            out.append(CGPoint(x: (c[i].x + n.x) / 2, y: (c[i].y + n.y) / 2))
        }
        return out
    }

    /// The paragraph box handle under a view point, if any.
    func boxHandle(atView p: CGPoint) -> Int? {
        let hs = boxHandlesInView
        guard let i = hs.indices.min(by: { hypot(hs[$0].x - p.x, hs[$0].y - p.y) < hypot(hs[$1].x - p.x, hs[$1].y - p.y) }),
              hypot(hs[i].x - p.x, hs[i].y - p.y) <= Self.handleSlop else { return nil }
        return i
    }

    func beginBoxResize(_ handle: Int) {
        guard syncWithDocument(), let session, text.boxSize != nil else { return }
        boxResize = BoxResize(handle: handle, start: text, snapper: session.makeSnapper(excluding: [layerID]))
        coalescingTyping = false
    }

    /// Drags the active box handle to a point in window coordinates; the text reflows live.
    func resizeBox(toWindowPoint w: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard syncWithDocument(), let r = boxResize, let session, let host = hostView else { return }
        var hostPoint = host.convert(w, from: nil)
        if !host.isFlipped { hostPoint.y = host.bounds.height - hostPoint.y }
        var p = session.viewport.viewToDocument(hostPoint, viewSize: host.bounds.size)
        let mods = CanvasNSView.modifiers(modifiers)
        if let snapper = r.snapper, !mods.disablesSnapping { p = snapper.snap(p, zoom: session.viewport.zoom) }
        var resized = TextBoxGeometry.resize(r.start, handle: r.handle, to: p)
        resized.string = text.string
        snapFeedback = r.snapper?.feedback(forPoint: TextBoxGeometry.handles(of: resized)[r.handle])
        guard resized != text else { session.invalidateOverlay(); return }
        text = resized
        layout = TextLayout(text)
        anchor = clamp(anchor, 0, layout.length)
        head = clamp(head, 0, layout.length)
        session.updateTextLive(layerID, text)
        updateLayout()
        session.invalidateOverlay()
    }

    func endBoxResize() {
        boxResize = nil
        snapFeedback = nil
        session?.invalidateOverlay()
        view.window?.invalidateCursorRects(for: view)
    }

    /// Nearest caret index to a point in the editor view's coordinates.
    func index(atView p: CGPoint) -> Int {
        layout.index(atLocal: p.applying(view.localToView.inverted()))
    }

    var string: NSString { text.string as NSString }

    // MARK: Editing

    /// Replaces `range` with `replacement`. `typing` coalesces consecutive keystrokes into one undo step.
    func replace(_ range: NSRange, with replacement: String, typing: Bool, selectAfter: NSRange? = nil) {
        guard syncWithDocument() else { return }
        let r = clampRange(range)
        let normalized = replacement.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if !(typing && coalescingTyping) { pushUndo() }
        coalescingTyping = typing
        redoStack.removeAll()
        let ns = NSMutableString(string: text.string)
        ns.replaceCharacters(in: r, with: normalized)
        let after = selectAfter ?? NSRange(location: r.location + (normalized as NSString).length, length: 0)
        apply(string: ns as String, anchor: after.location, head: after.location + after.length)
    }

    private func apply(string newString: String, anchor newAnchor: Int, head newHead: Int) {
        guard let session else { return }
        guard session.document.layer(layerID) != nil else { end(commit: false); return }
        let oldWidth = layout.size.width
        text.string = newString
        var newLayout = TextLayout(text)
        // Point text keeps its alignment anchor fixed (center/right text grows both ways / leftward).
        if text.boxSize == nil {
            let flush: CGFloat = switch text.alignment { case .center: 0.5; case .right: 1; default: 0 }
            let dx = (oldWidth - newLayout.size.width) * flush
            if dx != 0 {
                let linear = CGAffineTransform(a: text.transform.a, b: text.transform.b, c: text.transform.c, d: text.transform.d, tx: 0, ty: 0)
                let shift = CGPoint(x: dx, y: 0).applying(linear)
                text.origin = text.origin + shift
                newLayout = TextLayout(text)
            }
        }
        layout = newLayout
        anchor = clamp(newAnchor, 0, layout.length)
        head = clamp(newHead, 0, layout.length)
        goalX = nil
        session.updateTextLive(layerID, text)
        updateLayout()
        view.restartBlink()
        session.invalidateOverlay()
    }

    func insert(_ s: String) {
        if let m = markedRange { markedRange = nil; replace(m, with: s, typing: true); return }
        replace(selection, with: s, typing: true)
    }

    func deleteBackward(word: Bool = false, toLineStart: Bool = false) {
        if selection.length > 0 { replace(selection, with: "", typing: false); return }
        let i = head
        guard i > 0 else { return }
        let start: Int
        if toLineStart {
            let line = layout.lines[layout.lineIndex(forCaret: i)]
            start = line.range.location < i ? line.range.location : i - 1
        } else if word {
            start = (NSAttributedString(string: text.string)).nextWord(from: i, forward: false)
        } else {
            start = string.rangeOfComposedCharacterSequence(at: i - 1).location
        }
        replace(NSRange(location: start, length: i - start), with: "", typing: false)
    }

    func deleteForward(word: Bool = false) {
        if selection.length > 0 { replace(selection, with: "", typing: false); return }
        let i = head
        guard i < string.length else { return }
        let end = word ? NSAttributedString(string: text.string).nextWord(from: i, forward: true)
                       : NSMaxRange(string.rangeOfComposedCharacterSequence(at: i))
        replace(NSRange(location: i, length: max(end - i, 1)), with: "", typing: false)
    }

    // MARK: Selection & navigation

    func setSelection(anchor a: Int, head h: Int, keepGoalX: Bool = false) {
        anchor = clamp(a, 0, string.length)
        head = clamp(h, 0, string.length)
        if !keepGoalX { goalX = nil }
        coalescingTyping = false
        view.restartBlink()
        view.needsDisplay = true
    }

    func select(_ range: NSRange) { setSelection(anchor: range.location, head: NSMaxRange(range)) }
    func selectAll() { setSelection(anchor: 0, head: string.length) }

    enum Motion { case left, right, wordLeft, wordRight, up, down, lineStart, lineEnd, documentStart, documentEnd }

    func move(_ motion: Motion, extend: Bool) {
        guard syncWithDocument() else { return }
        let len = string.length
        // Plain left/right collapse an existing selection to its edge.
        if !extend, selection.length > 0, motion == .left || motion == .right {
            let edge = motion == .left ? selection.location : NSMaxRange(selection)
            setSelection(anchor: edge, head: edge)
            return
        }
        var keepGoal = false
        let target: Int
        switch motion {
        case .left: target = head > 0 ? string.rangeOfComposedCharacterSequence(at: head - 1).location : 0
        case .right: target = head < len ? NSMaxRange(string.rangeOfComposedCharacterSequence(at: head)) : len
        case .wordLeft: target = head > 0 ? NSAttributedString(string: text.string).nextWord(from: head, forward: false) : 0
        case .wordRight: target = head < len ? NSAttributedString(string: text.string).nextWord(from: head, forward: true) : len
        case .up, .down:
            let n = layout.lineIndex(forCaret: head)
            let x = goalX ?? layout.caretX(head, inLine: n)
            let m = motion == .up ? n - 1 : n + 1
            if m < 0 { target = 0 } else if m >= layout.lines.count { target = len } else { target = layout.index(inLine: m, atX: x) }
            goalX = x
            keepGoal = true
        case .lineStart: target = layout.lines[layout.lineIndex(forCaret: head)].range.location
        case .lineEnd: target = layout.lines[layout.lineIndex(forCaret: head)].contentEnd
        case .documentStart: target = 0
        case .documentEnd: target = len
        }
        setSelection(anchor: extend ? anchor : target, head: target, keepGoalX: keepGoal)
    }

    func wordRange(at i: Int) -> NSRange {
        guard string.length > 0 else { return NSRange(location: 0, length: 0) }
        return NSAttributedString(string: text.string).doubleClick(at: min(i, string.length - 1))
    }

    func paragraphRange(at i: Int) -> NSRange {
        string.paragraphRange(for: NSRange(location: min(i, string.length), length: 0))
    }

    // MARK: Undo

    private func pushUndo() {
        undoStack.append(Snapshot(string: text.string, anchor: anchor, head: head))
        if undoStack.count > 200 { undoStack.removeFirst() }
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func undo() {
        guard syncWithDocument() else { return }
        guard let s = undoStack.popLast() else { NSSound.beep(); return }
        redoStack.append(Snapshot(string: text.string, anchor: anchor, head: head))
        coalescingTyping = false
        markedRange = nil
        apply(string: s.string, anchor: s.anchor, head: s.head)
    }

    func redo() {
        guard syncWithDocument() else { return }
        guard let s = redoStack.popLast() else { NSSound.beep(); return }
        undoStack.append(Snapshot(string: text.string, anchor: anchor, head: head))
        coalescingTyping = false
        markedRange = nil
        apply(string: s.string, anchor: s.anchor, head: s.head)
    }

    // MARK: Clipboard

    func copySelection() {
        guard selection.length > 0 else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(string.substring(with: selection), forType: .string)
    }

    func cutSelection() {
        guard selection.length > 0 else { return }
        copySelection()
        replace(selection, with: "", typing: false)
    }

    /// Pastes plain text only.
    func paste() {
        guard let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else { NSSound.beep(); return }
        markedRange = nil
        replace(selection, with: s, typing: false)
    }

    func clampRange(_ r: NSRange) -> NSRange {
        let len = string.length
        let loc = clamp(r.location == NSNotFound ? len : r.location, 0, len)
        return NSRange(location: loc, length: clamp(r.length, 0, len - loc))
    }
}
