// What SwiftUI can't set in the menu bar.
//
// View comes after Filter in the menu bar. Chroma builds its own View menu (a `CommandMenu`, which
// SwiftUI inserts after Filter) and hides SwiftUI's system View menu, which then only holds the full-screen and
// tab-bar items AppKit adds (the same commands are in our View menu). The system item is hidden rather than
// moved or removed: SwiftUI updates the menu bar by position.
//
// Curves has ⌘M, the key macOS gives Minimize, so Minimize moves to ⌃⌘M.
import AppKit

@MainActor
enum MainMenu {
    private static var observers: [any NSObjectProtocol] = []
    private static var isScheduled = false

    static func install() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { schedule() }
            })
        }
        enforce()
    }

    /// AppKit posts a shortcut's change while it holds the lock that changing a shortcut takes, so a change made from
    /// the notification waits for itself forever. It waits for the run loop's next turn instead.
    private static func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                isScheduled = false
                enforce()
            }
        }
    }

    /// Puts back what SwiftUI or AppKit changed. Never call it from a menu notification. Cheap: a scan of two dozen items.
    static func enforce() {
        guard !observers.isEmpty, let menu = NSApp.mainMenu else { return }
        for item in menu.items.first(where: { $0.title == "Window" })?.submenu?.items ?? []
        where item.action == #selector(NSWindow.performMiniaturize) {
            if item.keyEquivalentModifierMask != [.command, .control] { item.keyEquivalentModifierMask = [.command, .control] }
            if item.keyEquivalent != "m" { item.keyEquivalent = "m" }
        }
        let items = menu.items
        guard let filter = items.firstIndex(where: { $0.title == "Filter" }),
              items[(filter + 1)...].contains(where: { $0.title == "View" }) else { return }
        for item in items[..<filter] where item.title == "View" && !item.isHidden {
            item.isHidden = true
        }
    }
}
