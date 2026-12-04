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
    /// All the character settings of what is typed next, once they differ from the caret's surroundings. The caret
    /// moving away drops them.
    private var caretStyle: TextRunStyle?
    /// Where the character settings go.
    var target: EditedTypeTarget { EditedTypeTarget(layer: layerID, string: text.string, selection: selection) }
    /// The selection widened to whole characters, so an emoji or an accented letter is never styled in part.
    private var styledRange: NSRange {
        selection.length == 0 ? selection : string.rangeOfComposedCharacterSequences(for: selection)
    }

    // MARK: Undo (inside the editing session)

    /// The text as it was before a step: its words, settings and box, with the selection, the caret's style and the
    /// options bar's settings.
    private struct Snapshot { var text: TextContent; var anchor: Int; var head: Int; var caretStyle: TextRunStyle?; var bar: TypeStyle }
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    /// The kind of edit the last step was made of, while more of the same still joins it.
    private enum OpenStep: Equatable { case typing, boxDrag, panelSetting, optionsBarSetting([PartialKeyPath<TypeStyle>]) }
    private var openStep: OpenStep?
    /// When the options bar last changed the text. It has no end of a gesture to tell, so a pause ends its step.
    private var lastOptionsBarChange = -TimeInterval.infinity
    private static let optionsBarPause: TimeInterval = 0.5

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
        publishStyle()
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
    /// Empty text removes the layer (without a history step when the layer was new; see `deleteEmptiedTextLayer`). Safe to call twice.
    public func end(commit: Bool) {
        guard !isEnded else { return }
        isEnded = true
        boxResize = nil   // Escape with a handle held: its size label goes with the edit
        snapFeedback = nil
        if let session {
            Self.unregister(self, for: session)
            EditedTypeStyle.shared.clear(layerID, in: session)
        }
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
                session.deleteEmptiedTextLayer(id, fallbackActive: fallbackActive)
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
        let paint = UsedPaint.color(text.typingStyle(at: NSMaxRange(selection)).color ?? text.color)
        if isNew {
            session.commit("Type Layer", painting: paint)
        } else if text != committedText || session.document.layer(id)?.name != committedLayer?.name {
            session.commit("Edit Type Layer", painting: paint)
        } else if let c = committedLayer {
            session.restoreCommittedLayer(c)   // unchanged: drop the re-rendered copy, no history step
        }
    }

    /// Commit from inside the editor (⌘Return, keypad Enter).
    func finish() { end(commit: true) }

    /// Escape: the layer goes back to how it was committed, and a new one goes away.
    func cancel() { end(commit: false) }

    // MARK: Settings from the options bar and the Properties panel

    /// The Type tool's settings in the options bar, with the size new text would get and the text color
    /// (the foreground color).
    private struct TypeStyle: Equatable {
        var fontName: String
        var fontSize: Double
        /// The size follows the canvas (Auto).
        var sizesItself: Bool
        var alignment: TextAlignment
        var antialiased: Bool
        var color: RGBA

        func changes(from old: Self) -> [PartialKeyPath<Self>] {
            var paths: [PartialKeyPath<Self>] = []
            if fontName != old.fontName { paths.append(\.fontName) }
            if fontSize != old.fontSize { paths.append(\.fontSize) }
            if alignment != old.alignment { paths.append(\.alignment) }
            if antialiased != old.antialiased { paths.append(\.antialiased) }
            if color != old.color { paths.append(\.color) }
            return paths
        }

        init(_ session: EditorSession) {
            let o = session.options.vector
            fontName = o.fontName
            fontSize = TypeSizing.newTextSize(o, canvas: session.document.size)
            sizesItself = o.autoFontSize
            alignment = o.textAlignment
            antialiased = o.textAntialiased
            color = session.foregroundColor
        }

        /// Puts what differs from `current` back in the options bar.
        func restore(over current: Self, in session: EditorSession) {
            var o = session.options.vector
            if fontName != current.fontName { o.fontName = fontName }
            if fontSize != current.fontSize, !sizesItself { o.fontSize = fontSize }
            o.autoFontSize = sizesItself
            if alignment != current.alignment { o.textAlignment = alignment }
            if antialiased != current.antialiased { o.textAntialiased = antialiased }
            session.options.vector = o
            if color != current.color { session.foregroundColor = color }
        }
    }

    /// The canvas calls this when the tool options or the foreground color change. A setting changed in the
    /// options bar while editing applies to the text being edited, character settings to the same letters as the
    /// Properties panel's; the edit's commit records it in the same history step as the typing.
    public func typeStyleChanged() {
        guard !isEnded, let session else { return }
        let old = appliedStyle, new = TypeStyle(session)
        // A step recorded here goes back to the old settings.
        defer { appliedStyle = new }
        guard new != old, syncWithDocument() else { return }
        var (t, caret) = styled(TextRunStyle(
            fontName: new.fontName != old.fontName ? new.fontName : nil,
            fontSize: new.fontSize != old.fontSize ? new.fontSize : nil,
            color: new.color != old.color ? new.color : nil
        ))
        if new.alignment != old.alignment { t.alignment = new.alignment }
        if new.antialiased != old.antialiased { t.antialiased = new.antialiased }
        guard t != text || caret != caretStyle else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastOptionsBarChange > Self.optionsBarPause, case .optionsBarSetting = openStep { openStep = nil }
        lastOptionsBarChange = now
        recordStep(.optionsBarSetting(new.changes(from: old)))
        restyled(t, caretStyle: caret)
    }

    /// A paragraph setting changed in the Properties panel: it applies to the text at once. Everything up to
    /// `finishRestyling` (a slider's drag, a number being typed) is one step.
    func restyle(_ style: TextContent) {
        guard syncWithDocument() else { return }
        var result = text
        result.lineSpacing = style.lineSpacing
        result.alignment = style.alignment
        result.antialiased = style.antialiased
        result.spaceBefore = style.spaceBefore
        result.spaceAfter = style.spaceAfter
        if text.boxSize != nil, let box = style.boxSize,
           session?.document.layer(layerID).flatMap(EditorSession.shapeLockReason) == nil { result.boxSize = box }
        guard result != text else { return }
        recordStep(.panelSetting)
        restyled(result, caretStyle: caretStyle)
    }

    /// A character setting changed in the Properties panel, in steps as `restyle` makes them.
    func restyleCharacter(_ change: TextRunStyle) {
        guard syncWithDocument() else { return }
        var change = change
        if let color = change.color, let session { change.color = session.document.constrainColor(color) }
        let (result, caret) = styled(change)
        guard result != text || caret != caretStyle else { return }
        recordStep(.panelSetting)
        restyled(result, caretStyle: caret)
    }

    /// The text with `change` made to the selected letters, or the style of what a caret types next.
    private func styled(_ change: TextRunStyle) -> (text: TextContent, caretStyle: TextRunStyle?) {
        guard change != TextRunStyle() else { return (text, caretStyle) }
        let range = styledRange
        guard range.length > 0 else {
            // With no letters yet, the layer's own settings are those of what is typed.
            let result = text.string.isEmpty ? text.settingCharacterStyle(change) : text
            let style = change.over(caretStyle ?? text.typingStyle(at: head))
            return (result, style == result.typingStyle(at: head) ? nil : style)
        }
        // The input method would put back what it wrote without the change.
        keepComposition()
        // Styling every letter styles the layer, which is then left without overrides.
        return (range.length == string.length ? text.settingCharacterStyle(change) : text.applyingCharacterStyle(change, to: range), nil)
    }

    private func restyled(_ newText: TextContent, caretStyle style: TextRunStyle?) {
        if newText != text {
            show(newText, anchor: anchor, head: head, caretStyle: style)
        } else {
            caretStyle = style
            publishStyle()
        }
    }

    /// Shows the panel the settings at the selection or caret. While a box handle is dragged the canvas shows the size,
    /// and the panel gets it at the end.
    private func publishStyle() {
        guard !isEnded, boxResize == nil, let session else { return }
        let characters = caretStyle.map { CharacterSettings(shared: $0, first: $0) } ?? text.characterSettings(in: styledRange)
        EditedTypeStyle.shared.publish(text, characters, of: layerID, in: session)
    }

    func finishRestyling() {
        if openStep == .panelSetting { openStep = nil }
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
        // The editor's own steps describe a text that no longer exists, and undoing one would undo that change too.
        undoStack.removeAll()
        redoStack.removeAll()
        openStep = nil
        if current.string != text.string { markedRange = nil }
        text = current
        layout = TextLayout(current)
        anchor = clamp(anchor, 0, layout.length)
        head = clamp(head, 0, layout.length)
        caretStyle = nil
        publishStyle()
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

    /// The editor with its view in `window`, if any.
    static func open(in window: NSWindow) -> InlineTextEditorController? {
        editors.values.lazy.compactMap(\.editor).first { !$0.isEnded && $0.view.window === window }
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
        openStep = nil
    }

    /// Drags the active box handle to a point in window coordinates; the text reflows live.
    func resizeBox(toWindowPoint w: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard syncWithDocument(), let r = boxResize, let session, let host = hostView else { return }
        var hostPoint = host.convert(w, from: nil)
        if !host.isFlipped { hostPoint.y = host.bounds.height - hostPoint.y }
        var p = session.viewport.viewToDocument(hostPoint, viewSize: host.bounds.size)
        let mods = CanvasNSView.modifiers(modifiers)
        if let snapper = r.snapper, !mods.disablesSnapping { p = snapper.snap(p, zoom: session.viewport.zoom) }
        let geometry = TextBoxGeometry.resize(r.start, handle: r.handle, to: p)
        var resized = text
        resized.origin = geometry.origin
        resized.boxSize = geometry.boxSize
        resized.transform = geometry.transform
        snapFeedback = r.snapper?.feedback(forPoint: TextBoxGeometry.handles(of: resized)[r.handle])
        guard resized != text else { session.invalidateOverlay(); return }
        recordStep(.boxDrag)
        show(resized, anchor: anchor, head: head, caretStyle: caretStyle)
    }

    func endBoxResize() {
        boxResize = nil
        publishStyle()
        snapFeedback = nil
        openStep = nil
        session?.invalidateOverlay()
        view.window?.invalidateCursorRects(for: view)
    }

    /// Nearest caret index to a point in the editor view's coordinates.
    func index(atView p: CGPoint) -> Int {
        layout.index(atLocal: p.applying(view.localToView.inverted()))
    }

    /// Whether a point in the editor view's coordinates is on the selected text.
    func isSelected(atView p: CGPoint) -> Bool {
        let local = p.applying(view.localToView.inverted())
        return selection.length > 0 && layout.selectionRects(for: selection).contains { $0.contains(local) }
    }

    var string: NSString { text.string as NSString }

    // MARK: Editing

    /// Replaces `range` with `replacement`, in the caret's style or that of the first letter replaced. `typing` coalesces
    /// consecutive keystrokes into one undo step. `composing` keeps the style for what follows an emptied composition.
    func replace(_ range: NSRange, with replacement: String, typing: Bool, selectAfter: NSRange? = nil, composing: Bool = false) {
        guard syncWithDocument() else { return }
        let r = clampRange(range)
        let normalized = replacement.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        recordStep(typing ? .typing : nil)
        let after = selectAfter ?? NSRange(location: r.location + normalized.utf16.count, length: 0)
        let style = caretStyle ?? (r.length > 0 ? text.typingStyle(at: r.location + 1) : nil)
        var t = text.replacingCharacters(in: r, with: normalized)
        let inserted = NSRange(location: r.location, length: normalized.utf16.count)
        var nextStyle: TextRunStyle?
        if let style, style != t.typingStyle(at: NSMaxRange(inserted)) {
            if inserted.length > 0 { t = t.applyingCharacterStyle(style, to: inserted) } else if composing { nextStyle = style }
        }
        // Point text keeps its alignment anchor fixed (center/right text grows both ways / leftward).
        if t.boxSize == nil {
            let flush: CGFloat = switch t.alignment { case .center: 0.5; case .right: 1; default: 0 }
            let dx = flush == 0 ? 0 : (layout.size.width - TextLayout(t).size.width) * flush
            if dx != 0 {
                let linear = CGAffineTransform(a: t.transform.a, b: t.transform.b, c: t.transform.c, d: t.transform.d, tx: 0, ty: 0)
                t.origin = t.origin + CGPoint(x: dx, y: 0).applying(linear)
            }
        }
        show(t, anchor: after.location, head: after.location + after.length, caretStyle: nextStyle)
        view.restartBlink()
    }

    /// Makes `newText` the edited text, in the layer and on the canvas.
    private func show(_ newText: TextContent, anchor newAnchor: Int, head newHead: Int, caretStyle style: TextRunStyle?) {
        guard let session else { return }
        text = newText
        layout = TextLayout(newText)
        anchor = clamp(newAnchor, 0, layout.length)
        head = clamp(newHead, 0, layout.length)
        goalX = nil
        caretStyle = style
        session.updateTextLive(layerID, newText)
        publishStyle()
        updateLayout()
        session.invalidateOverlay()
    }

    // MARK: Input-method composition

    /// Ends the composition and keeps its text, as a click does.
    func keepComposition() {
        guard markedRange != nil else { return }
        view.inputContext?.discardMarkedText()
        markedRange = nil
        view.needsDisplay = true
    }

    /// Ends the composition and takes its text out.
    func discardComposition() {
        guard let m = markedRange else { return }
        keepComposition()
        replace(m, with: "", typing: true, composing: true)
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
        let before = selection
        anchor = clamp(a, 0, string.length)
        head = clamp(h, 0, string.length)
        if selection != before {
            caretStyle = nil
            publishStyle()
        }
        if !keepGoalX { goalX = nil }
        openStep = nil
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

    private var snapshot: Snapshot { Snapshot(text: text, anchor: anchor, head: head, caretStyle: caretStyle, bar: appliedStyle) }
    private func differs(_ s: Snapshot) -> Bool { s.text != text || s.caretStyle != caretStyle }

    /// Call before changing the text. An edit of the kind still open joins the last step; any other, and every edit
    /// with no kind, starts one.
    private func recordStep(_ kind: OpenStep?) {
        if kind == nil || kind != openStep {
            undoStack.append(snapshot)
            if undoStack.count > 200 { undoStack.removeFirst() }
        }
        openStep = kind
        redoStack.removeAll()
    }

    /// A step that came to nothing (a slider or box handle dragged back to where it was) isn't one to undo.
    var canUndo: Bool { undoStack.contains(where: differs) }
    var canRedo: Bool { redoStack.contains(where: differs) }

    func undo() { restore(from: \.undoStack, to: \.redoStack) }
    func redo() { restore(from: \.redoStack, to: \.undoStack) }

    private func restore(from source: ReferenceWritableKeyPath<InlineTextEditorController, [Snapshot]>,
                         to other: ReferenceWritableKeyPath<InlineTextEditorController, [Snapshot]>) {
        guard syncWithDocument() else { return }
        keepComposition()
        // A handle still held doesn't resize on from before the undo.
        boxResize = nil
        snapFeedback = nil
        openStep = nil
        while let s = self[keyPath: source].popLast() {
            guard differs(s) else { continue }
            self[keyPath: other].append(snapshot)
            show(s.text, anchor: s.anchor, head: s.head, caretStyle: s.caretStyle)
            let current = appliedStyle
            appliedStyle = s.bar
            if let session, s.bar != current { s.bar.restore(over: current, in: session) }
            view.restartBlink()
            return
        }
        NSSound.beep()
    }

    /// What the menus offer while the editor has focus.
    var actions: TextActions {
        TextActions(canUndo: canUndo, canRedo: canRedo, copyReason: selection.length > 0 ? nil : "Select some text first.",
                    pasteReason: Self.clipboardHasText ? nil : "The clipboard has no text.")
    }

    // MARK: Clipboard

    /// Asked after every event, so the types are read once per change of the clipboard.
    private static var clipboardHasText: Bool {
        let pb = NSPasteboard.general
        if clipboardText.change != pb.changeCount { clipboardText = (pb.changeCount, pb.availableType(from: [.string]) != nil) }
        return clipboardText.hasText
    }
    private static var clipboardText = (change: -1, hasText: false)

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
        keepComposition()
        replace(selection, with: s, typing: false)
    }

    func clampRange(_ r: NSRange) -> NSRange {
        let len = string.length
        let loc = clamp(r.location == NSNotFound ? len : r.location, 0, len)
        return NSRange(location: loc, length: clamp(r.length, 0, len - loc))
    }
}
