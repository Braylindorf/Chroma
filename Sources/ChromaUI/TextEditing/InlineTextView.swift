// The input view of the inline text editor: first responder while editing, handles keys / IME / mouse, and
// draws only caret, selection and composition underline (the glyphs themselves are the layer's live render on
// the canvas underneath).
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

@MainActor
final class InlineTextView: NSView, NSTextInputClient, NSMenuItemValidation {
    weak var controller: InlineTextEditorController?
    /// Text-local → this view's coordinates.
    var localToView: CGAffineTransform = .identity
    var zoom: Double = 1
    /// Matches the host so frame math is a plain offset.
    var flippedHost = true

    private var caretOn = true
    private(set) var blinkTimer: Timer?

    static let caretWidth: CGFloat = 1.5
    static let blinkInterval: TimeInterval = 0.53
    static let selectionAlpha: CGFloat = 0.35
    static let markedUnderlineWidth: CGFloat = 1.5

    override var isFlipped: Bool { flippedHost }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    override func becomeFirstResponder() -> Bool {
        restartBlink()
        return true
    }
    override func resignFirstResponder() -> Bool {
        stopBlink()
        needsDisplay = true
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopBlink()
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(keyStatusChanged), name: name, object: window)
            }
        }
        guard let window, controller != nil else { return }
        if window.firstResponder === self { restartBlink() }
        else { window.makeFirstResponder(self) }
    }

    @objc private func keyStatusChanged(_ notification: Notification) {
        if notification.name == NSWindow.didBecomeKeyNotification {
            restartBlink()
        } else {
            stopBlink()
            needsDisplay = true
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
        guard let c = controller else { return }
        let s = InlineTextEditorController.handleSlop
        for (i, p) in c.boxHandlesInView.enumerated() {
            addCursorRect(CGRect(x: p.x - s, y: p.y - s, width: s * 2, height: s * 2), cursor: Self.resizeCursor(handle: i))
        }
    }

    /// Frame-resize cursors for the box handles (BoxHandles order, clockwise from the top-left).
    static func resizeCursor(handle: Int) -> NSCursor {
        let positions: [NSCursor.FrameResizePosition] = [.topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left]
        return NSCursor.frameResize(position: positions[handle % 8], directions: .all)
    }

    // MARK: Caret blink

    func restartBlink() {
        stopBlink()
        needsDisplay = true
        guard let window, window.isKeyWindow, window.firstResponder === self else { return }
        caretOn = true
        blinkTimer = Timer.scheduledTimer(withTimeInterval: Self.blinkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.caretOn.toggle()
                self.needsDisplay = true
            }
        }
    }

    func stopBlink() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        caretOn = false
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let c = controller, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let layout = c.layout
        var t = localToView
        let sel = c.selection
        if sel.length > 0 {
            ctx.setFillColor(NSColor(Theme.accent).withAlphaComponent(Self.selectionAlpha).cgColor)
            for r in layout.selectionRects(for: sel) {
                ctx.addPath(CGPath(rect: r, transform: &t))
            }
            ctx.fillPath()
        }
        if let m = c.markedRange, m.length > 0 {
            ctx.setStrokeColor(NSColor(Theme.accent).cgColor)
            ctx.setLineWidth(Self.markedUnderlineWidth)
            for r in layout.selectionRects(for: m) {
                guard let line = layout.lines.first(where: { abs($0.top - r.minY) < 0.01 }) else { continue }
                let y = min(r.maxY, line.baseline + line.descent * 0.6)
                ctx.move(to: CGPoint(x: r.minX, y: y).applying(t))
                ctx.addLine(to: CGPoint(x: r.maxX, y: y).applying(t))
            }
            ctx.strokePath()
        }
        if sel.length == 0, caretOn, window?.firstResponder === self {
            let (top, bottom) = layout.caret(at: c.head)
            ctx.setStrokeColor(NSColor.textInsertionPointColor.cgColor)
            ctx.setLineWidth(Self.caretWidth)
            ctx.setLineCap(.butt)
            ctx.move(to: top.applying(t))
            ctx.addLine(to: bottom.applying(t))
            ctx.strokePath()
        }
    }

    // MARK: Keyboard

    /// The key being handled was pressed during an input-method composition, which takes it first.
    private var composingKey = false

    override func keyDown(with event: NSEvent) {
        guard let c = controller else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        composingKey = hasMarkedText()
        defer { composingKey = false }
        if !composingKey {
            // Escape cancels. ⌘Return and keypad Enter commit (Return alone types a newline).
            if event.keyCode == 53 { c.cancel(); return }
            if event.keyCode == 76 || (event.keyCode == 36 && flags.contains(.command)) { c.finish(); return }
        }
        if inputContext?.handleEvent(event) != true { interpretKeyEvents([event]) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let c = controller, event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 { c.finish(); return true }
        guard let action = TextEditingKeys.action(for: event) else { return false }
        return NSApp.sendAction(action, to: self, from: nil)
    }

    /// Standard key bindings land here; unknown commands are swallowed so they never reach canvas tools.
    override func doCommand(by selector: Selector) {
        if responds(to: selector) { perform(selector, with: nil) }
    }

    override func insertNewline(_ sender: Any?) { controller?.insert("\n") }
    override func insertLineBreak(_ sender: Any?) { controller?.insert("\n") }
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) { controller?.insert("\n") }
    override func insertTab(_ sender: Any?) { controller?.insert("\t") }
    override func insertTabIgnoringFieldEditor(_ sender: Any?) { controller?.insert("\t") }
    /// Escape that the input method passed on, or ⌘.
    override func cancelOperation(_ sender: Any?) {
        if composingKey || hasMarkedText() { controller?.discardComposition() } else { controller?.cancel() }
    }

    override func deleteBackward(_ sender: Any?) { controller?.deleteBackward() }
    override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) { controller?.deleteBackward() }
    override func deleteWordBackward(_ sender: Any?) { controller?.deleteBackward(word: true) }
    override func deleteToBeginningOfLine(_ sender: Any?) { controller?.deleteBackward(toLineStart: true) }
    override func deleteForward(_ sender: Any?) { controller?.deleteForward() }
    override func deleteWordForward(_ sender: Any?) { controller?.deleteForward(word: true) }

    override func moveLeft(_ sender: Any?) { controller?.move(.left, extend: false) }
    override func moveRight(_ sender: Any?) { controller?.move(.right, extend: false) }
    override func moveUp(_ sender: Any?) { controller?.move(.up, extend: false) }
    override func moveDown(_ sender: Any?) { controller?.move(.down, extend: false) }
    override func moveBackward(_ sender: Any?) { controller?.move(.left, extend: false) }
    override func moveForward(_ sender: Any?) { controller?.move(.right, extend: false) }
    override func moveWordLeft(_ sender: Any?) { controller?.move(.wordLeft, extend: false) }
    override func moveWordRight(_ sender: Any?) { controller?.move(.wordRight, extend: false) }
    override func moveToBeginningOfLine(_ sender: Any?) { controller?.move(.lineStart, extend: false) }
    override func moveToEndOfLine(_ sender: Any?) { controller?.move(.lineEnd, extend: false) }
    override func moveToLeftEndOfLine(_ sender: Any?) { controller?.move(.lineStart, extend: false) }
    override func moveToRightEndOfLine(_ sender: Any?) { controller?.move(.lineEnd, extend: false) }
    override func moveToBeginningOfParagraph(_ sender: Any?) { controller?.move(.lineStart, extend: false) }
    override func moveToEndOfParagraph(_ sender: Any?) { controller?.move(.lineEnd, extend: false) }
    override func moveToBeginningOfDocument(_ sender: Any?) { controller?.move(.documentStart, extend: false) }
    override func moveToEndOfDocument(_ sender: Any?) { controller?.move(.documentEnd, extend: false) }

    override func moveLeftAndModifySelection(_ sender: Any?) { controller?.move(.left, extend: true) }
    override func moveRightAndModifySelection(_ sender: Any?) { controller?.move(.right, extend: true) }
    override func moveUpAndModifySelection(_ sender: Any?) { controller?.move(.up, extend: true) }
    override func moveDownAndModifySelection(_ sender: Any?) { controller?.move(.down, extend: true) }
    override func moveBackwardAndModifySelection(_ sender: Any?) { controller?.move(.left, extend: true) }
    override func moveForwardAndModifySelection(_ sender: Any?) { controller?.move(.right, extend: true) }
    override func moveWordLeftAndModifySelection(_ sender: Any?) { controller?.move(.wordLeft, extend: true) }
    override func moveWordRightAndModifySelection(_ sender: Any?) { controller?.move(.wordRight, extend: true) }
    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) { controller?.move(.lineStart, extend: true) }
    override func moveToEndOfLineAndModifySelection(_ sender: Any?) { controller?.move(.lineEnd, extend: true) }
    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) { controller?.move(.lineStart, extend: true) }
    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) { controller?.move(.lineEnd, extend: true) }
    override func moveParagraphBackwardAndModifySelection(_ sender: Any?) { controller?.move(.lineStart, extend: true) }
    override func moveParagraphForwardAndModifySelection(_ sender: Any?) { controller?.move(.lineEnd, extend: true) }
    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) { controller?.move(.documentStart, extend: true) }
    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) { controller?.move(.documentEnd, extend: true) }
    override func pageUp(_ sender: Any?) { controller?.move(.documentStart, extend: false) }
    override func pageDown(_ sender: Any?) { controller?.move(.documentEnd, extend: false) }
    override func scrollToBeginningOfDocument(_ sender: Any?) { controller?.move(.documentStart, extend: false) }
    override func scrollToEndOfDocument(_ sender: Any?) { controller?.move(.documentEnd, extend: false) }

    override func selectAll(_ sender: Any?) { controller?.selectAll() }
    @objc func copy(_ sender: Any?) { controller?.copySelection() }
    @objc func cut(_ sender: Any?) { controller?.cutSelection() }
    @objc func paste(_ sender: Any?) { controller?.paste() }
    @objc func pasteAsPlainText(_ sender: Any?) { controller?.paste() }
    @objc func undo(_ sender: Any?) { controller?.undo() }
    @objc func redo(_ sender: Any?) { controller?.redo() }

    // MARK: Context menu

    /// A right-click on the selection acts on it; anywhere else it moves the caret there first.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let c = controller else { return nil }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        c.keepComposition()
        let p = convert(event.locationInWindow, from: nil)
        if !c.isSelected(atView: p) {
            let i = c.index(atView: p)
            c.setSelection(anchor: i, head: i)
        }
        let menu = NSMenu()
        // Only these items: macOS would add Services and Writing Tools.
        menu.allowsContextMenuPlugIns = false
        menu.automaticallyInsertsWritingToolsItems = false
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        add("Cut", #selector(cut(_:)))
        add("Copy", #selector(copy(_:)))
        add("Paste", #selector(paste(_:)))
        menu.addItem(.separator())
        add("Select All", #selector(selectAll(_:)))
        return menu
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let actions = controller?.actions else { return false }
        switch item.action {
        case #selector(undo(_:)): return actions.canUndo
        case #selector(redo(_:)): return actions.canRedo
        case #selector(cut(_:)), #selector(copy(_:)): item.toolTip = actions.copyReason
        case #selector(paste(_:)), #selector(pasteAsPlainText(_:)): item.toolTip = actions.pasteReason
        default: return true
        }
        return item.toolTip == nil
    }

    // MARK: Mouse

    private var dragAnchorRange = NSRange(location: 0, length: 0)
    private var dragGranularity = 1

    override func mouseDown(with event: NSEvent) {
        guard let c = controller else { return }
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        if let handle = c.boxHandle(atView: convert(event.locationInWindow, from: nil)) {
            c.beginBoxResize(handle)
            return
        }
        c.keepComposition()
        let i = c.index(atView: convert(event.locationInWindow, from: nil))
        dragGranularity = min(event.clickCount, 3)
        switch dragGranularity {
        case 2: dragAnchorRange = c.wordRange(at: i); c.select(dragAnchorRange)
        case 3: dragAnchorRange = c.paragraphRange(at: i); c.select(dragAnchorRange)
        default:
            dragAnchorRange = NSRange(location: i, length: 0)
            if event.modifierFlags.contains(.shift) { c.setSelection(anchor: c.anchor, head: i) } else { c.setSelection(anchor: i, head: i) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let c = controller else { return }
        if c.isResizingBox {
            c.resizeBox(toWindowPoint: event.locationInWindow, modifiers: event.modifierFlags)
            return
        }
        let i = c.index(atView: convert(event.locationInWindow, from: nil))
        let unit: NSRange = switch dragGranularity {
        case 2: c.wordRange(at: i)
        case 3: c.paragraphRange(at: i)
        default: NSRange(location: i, length: 0)
        }
        let lo = min(dragAnchorRange.location, unit.location)
        let hi = max(NSMaxRange(dragAnchorRange), NSMaxRange(unit))
        if unit.location < dragAnchorRange.location { c.setSelection(anchor: hi, head: lo) } else { c.setSelection(anchor: lo, head: hi) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let c = controller, c.isResizingBox else { return }
        c.resizeBox(toWindowPoint: event.locationInWindow, modifiers: event.modifierFlags)
        c.endBoxResize()
    }

    // MARK: NSTextInputClient

    private func plain(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let c = controller else { return }
        let s = plain(string)
        if replacementRange.location != NSNotFound {
            c.markedRange = nil
            c.replace(replacementRange, with: s, typing: true)
        } else {
            c.insert(s)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let c = controller else { return }
        let s = plain(string)
        let target = replacementRange.location != NSNotFound ? replacementRange : (c.markedRange ?? c.selection)
        let r = c.clampRange(target)
        let length = (s as NSString).length
        let sel = NSRange(location: r.location + min(selectedRange.location, length),
                          length: min(selectedRange.length, max(0, length - selectedRange.location)))
        c.markedRange = nil
        c.replace(r, with: s, typing: true, selectAfter: sel, composing: true)
        c.markedRange = length > 0 ? NSRange(location: r.location, length: length) : nil
        needsDisplay = true
    }

    func unmarkText() {
        controller?.markedRange = nil
        needsDisplay = true
    }

    func selectedRange() -> NSRange { controller?.selection ?? NSRange(location: NSNotFound, length: 0) }

    func markedRange() -> NSRange { controller?.markedRange ?? NSRange(location: NSNotFound, length: 0) }

    func hasMarkedText() -> Bool { controller?.markedRange != nil }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let c = controller else { return nil }
        let r = c.clampRange(range)
        actualRange?.pointee = r
        return NSAttributedString(string: c.string.substring(with: r))
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let c = controller, let window else { return .zero }
        let r = c.clampRange(range)
        actualRange?.pointee = r
        let layout = c.layout
        var local: CGRect
        if let first = layout.selectionRects(for: r).first {
            local = first
        } else {
            let (top, bottom) = layout.caret(at: r.location)
            local = CGRect(x: top.x, y: top.y, width: 1, height: bottom.y - top.y)
        }
        let inView = local.applying(localToView)
        return window.convertToScreen(convert(inView, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let c = controller, let window else { return NSNotFound }
        let inWindow = window.convertPoint(fromScreen: point)
        return c.index(atView: convert(inWindow, from: nil))
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? { "Text layer" }
    override func accessibilityValue() -> Any? { controller?.text.string }
    override func accessibilitySelectedTextRange() -> NSRange { controller?.selection ?? NSRange(location: 0, length: 0) }
}
