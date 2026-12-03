// When typing goes to text, and the editing commands that go there with it.
import AppKit

/// The one rule for "typing goes to text": the key window's focus is in an AppKit text view (a field's editor, in any
/// window or dialog) or in the inline type editor on the canvas. Standard editing actions then act on that text
/// and never on the document.
@MainActor
enum TextResponder {
    static func isText(_ responder: NSResponder?) -> Bool { responder is NSText || responder is InlineTextView }

    private static var focused: NSResponder? {
        let responder = NSApp.keyWindow?.firstResponder
        return isText(responder) ? responder : nil
    }

    static var isActive: Bool { focused != nil }

    /// What the focused text can do now. AppKit's text views are offered every action and sort it out themselves.
    static var actions: TextActions { (focused as? InlineTextView)?.controller?.actions ?? TextActions() }

    /// Sends `selector` to the focused text. Returns false when typing doesn't go to text.
    @discardableResult
    static func send(_ selector: Selector) -> Bool {
        guard isActive else { return false }
        NSApp.sendAction(selector, to: nil, from: nil)
        return true
    }
}

/// Which editing actions the focused text can take, and why not (a disabled item's help tag).
struct TextActions: Equatable {
    var canUndo = true
    var canRedo = true
    /// Why Cut and Copy can't act: nothing is selected.
    var copyReason: String?
    var pasteReason: String?
}

/// Standard text-editing shortcuts (⌘A ⌘C ⌘X ⌘V ⌘Z ⇧⌘Z) always reach focused text first, including fields in
/// sheets, where the document menus are disabled. SwiftUI only refreshes command enablement when menus open or
/// session state changes, not when a field gains focus, so relying on the menu items alone let a disabled
/// "Select All" swallow ⌘A while typing in a dialog field.
@MainActor
enum TextEditingKeys {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard let responder = (event.window ?? NSApp.keyWindow)?.firstResponder, TextResponder.isText(responder),
              let action = action(for: event) else { return false }
        return NSApp.sendAction(action, to: responder, from: nil)
    }

    /// The editing action a key press stands for. Other ⌘ combinations (⇧⌘C, ⌥⌘C) belong to the menus.
    static func action(for event: NSEvent) -> Selector? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
              let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        return switch (key, flags.contains(.shift)) {
        case ("a", false): #selector(NSText.selectAll(_:))
        case ("c", false): #selector(NSText.copy(_:))
        case ("x", false): #selector(NSText.cut(_:))
        case ("v", false): #selector(NSText.paste(_:))
        case ("z", false): Selector(("undo:"))
        case ("z", true): Selector(("redo:"))
        default: nil
        }
    }
}
