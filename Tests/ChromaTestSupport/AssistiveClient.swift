import AppKit

/// SwiftUI builds its accessibility elements only while an assistive app is at work. That is one switch for the whole
/// process and suites run side by side, so it stays on until the last hosted view that needs it has closed.
@MainActor
enum AssistiveClient {
    private static var users: Set<ObjectIdentifier> = []

    static func begin(_ user: AnyObject) {
        users.insert(ObjectIdentifier(user))
        set(true)
    }

    static func end(_ user: AnyObject) {
        guard users.remove(ObjectIdentifier(user)) != nil, users.isEmpty else { return }
        set(false)
    }

    private static func set(_ on: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on),
                                         with: "AXEnhancedUserInterface")
    }
}
