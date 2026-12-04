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
    /// AppKit posts an item's change before it is done, and stops for good at another change made from there.
    private static var isChanging = false

    static func install() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                // Cheap: a scan of two dozen items.
                MainActor.assumeIsolated { enforce() }
            })
        }
        enforce()
    }

    private static func enforce() {
        guard !isChanging, let menu = NSApp.mainMenu else { return }
        isChanging = true
        defer { isChanging = false }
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
