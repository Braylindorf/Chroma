import AppKit

/// Standard text-editing shortcuts (⌘A ⌘C ⌘X ⌘V ⌘Z ⇧⌘Z) always reach a focused text field first —
/// including fields in sheets, where the document menus are disabled. SwiftUI only refreshes command
/// enablement when menus open or session state changes, not when a field gains focus, so relying on
/// the menu items alone let a disabled "Select All" swallow ⌘A while typing in a dialog field.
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
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
              let window = event.window ?? NSApp.keyWindow, window.firstResponder is NSText,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let shift = flags.contains(.shift)
        let action: Selector? = switch (key, shift) {
        case ("a", false): #selector(NSText.selectAll(_:))
        case ("c", false): #selector(NSText.copy(_:))
        case ("x", false): #selector(NSText.cut(_:))
        case ("v", false): #selector(NSText.paste(_:))
        case ("z", false): Selector(("undo:"))
        case ("z", true): Selector(("redo:"))
        default: nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: window.firstResponder, from: nil)
    }
}
