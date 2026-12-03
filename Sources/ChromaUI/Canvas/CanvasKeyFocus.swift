// Keyboard focus in a document window: it rests on the canvas (or the inline type editor while one is open).
import AppKit

/// Makes the canvas its window's resting first responder.
///
/// A window that opens without an `initialFirstResponder` gives focus to the first view in its key-view loop.
/// In a document window that is a SwiftUI control in the dock (the Color panel's square, or whichever panel
/// comes first in the loop), which then draws its focus ring and takes Return, Escape, Delete and the arrows
/// away from the tools. So the canvas is the window's initial first responder, takes focus when it first joins
/// a window (whatever the window picked before it arrived), and takes it back whenever focus falls to the
/// window itself, as it does when the view holding it leaves the window. Panel controls get focus only when
/// the user Tabs to one or clicks a field.
@MainActor
final class CanvasKeyFocus {
    /// The view that should hold focus: the canvas, or the inline type editor while one is open.
    private let target: () -> NSView?
    private weak var canvas: NSView?
    private weak var window: NSWindow?
    private var observation: NSKeyValueObservation?
    private var tookOpeningFocus = false

    init(canvas: NSView, target: @escaping () -> NSView?) {
        self.canvas = canvas
        self.target = target
    }

    /// The canvas joined `w`.
    func attach(to w: NSWindow) {
        window = w
        w.initialFirstResponder = canvas
        observation = w.observe(\.firstResponder, options: [.new]) { [weak self] w, _ in
            // Not from inside AppKit's responder change: take focus once it settles.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.restoreIfUnfocused(w) } }
        }
        if tookOpeningFocus {
            restoreIfUnfocused(w)
        } else {
            tookOpeningFocus = true
            takeOpeningFocus(w)
            // SwiftUI can show the window, and AppKit pick its first key view, after the canvas joined it.
            DispatchQueue.main.async { [weak self, weak w] in
                MainActor.assumeIsolated { if let w { self?.takeOpeningFocus(w) } }
            }
        }
    }

    /// The canvas left its window.
    func detach() {
        observation?.invalidate()
        observation = nil
        if let w = window, w.initialFirstResponder === canvas { w.initialFirstResponder = nil }
        window = nil
    }

    /// Puts focus on the canvas (or the open type editor) now.
    func focus(in w: NSWindow) {
        guard let v = target(), v.window === w, w.firstResponder !== v else { return }
        w.makeFirstResponder(v)
    }

    /// Nothing the user chose can hold focus yet in a window that has just opened; only a text field being
    /// typed into keeps it.
    private func takeOpeningFocus(_ w: NSWindow) {
        guard w === window, !Self.isTyping(w.firstResponder) else { return }
        focus(in: w)
    }

    private func restoreIfUnfocused(_ w: NSWindow) {
        guard w === window, w.firstResponder === w || w.firstResponder == nil else { return }
        focus(in: w)
    }

    /// A text field's field editor, or the inline type editor.
    private static func isTyping(_ r: NSResponder?) -> Bool { r is NSText || r is InlineTextView }
}
