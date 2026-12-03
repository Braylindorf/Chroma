// Which presses in a document window end inline type editing, and the region that keeps it open.
import AppKit
import SwiftUI

/// Where a press ends inline type editing.
///
/// A press on the canvas (or its rulers) goes to the Type tool, which commits when it lands outside the text.
/// A press in a region marked `keepsTextEditing()` (the options bar, whose Type controls change the text being
/// edited) leaves the editor open. A press anywhere else in the window's content (the dock and its tabs, the
/// tool palette, the status bar, empty space) commits the edit before the press does its own work. Presses in
/// the title bar, the window tabs and other windows (sheets, popovers, menus) leave editing alone.
@MainActor
enum TextEditingClicks {
    /// `point` is in window coordinates.
    static func endsEditing(at point: CGPoint, in window: NSWindow, canvasArea: NSView) -> Bool {
        guard window.contentLayoutRect.contains(point), let content = window.contentView else { return false }
        if contains(canvasArea, point) { return false }
        return !regions(in: content).contains { contains($0, point) }
    }

    /// Commits a text field being edited in `window` (its field editor holds focus) when `point` lands outside
    /// the field, by moving focus to `restingFocus`. The field's end-editing handler then commits as it does on
    /// any focus loss.
    static func endFieldEditing(outside point: CGPoint, in window: NSWindow, restingFocus: NSView) {
        guard let editor = window.firstResponder as? NSText, editor.isFieldEditor,
              let field = editor.delegate as? NSView, field.window === window,
              !contains(field, point), restingFocus.window === window else { return }
        window.makeFirstResponder(restingFocus)
    }

    private static func contains(_ view: NSView, _ windowPoint: CGPoint) -> Bool {
        !view.isHiddenOrHasHiddenAncestor && view.convert(view.bounds, to: nil).contains(windowPoint)
    }

    private static func regions(in view: NSView) -> [KeepsTextEditingView] {
        if let v = view as? KeepsTextEditingView { return [v] }
        return view.subviews.flatMap(regions(in:))
    }
}

/// Marks a view's area as one where a press keeps inline type editing open (see `TextEditingClicks`).
final class KeepsTextEditingView: NSView {
    /// Only marks an area; presses go to the views on top of it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct KeepsTextEditingMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> KeepsTextEditingView { KeepsTextEditingView() }
    func updateNSView(_ v: KeepsTextEditingView, context: Context) {}
}

extension View {
    /// Presses in this view keep the inline type editor open: its controls apply to the text being edited.
    func keepsTextEditing() -> some View { background(KeepsTextEditingMarker()) }
}
