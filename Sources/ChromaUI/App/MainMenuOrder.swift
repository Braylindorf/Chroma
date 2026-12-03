// View comes after Filter in the menu bar. Chroma builds its own View menu (a `CommandMenu`, which
// SwiftUI inserts after Filter) and hides SwiftUI's system View menu, which then only holds the full-screen and
// tab-bar items AppKit adds (the same commands are in our View menu). The system item is hidden rather than
// moved or removed: SwiftUI updates the menu bar by position.
import AppKit

@MainActor
enum MainMenuOrder {
    private static var observers: [any NSObjectProtocol] = []

    static func install() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                // Cheap: a scan of a dozen titles.
                MainActor.assumeIsolated { enforce() }
            })
        }
        enforce()
    }

    static func enforce() {
        guard let menu = NSApp.mainMenu else { return }
        let items = menu.items
        guard let filter = items.firstIndex(where: { $0.title == "Filter" }),
              items[(filter + 1)...].contains(where: { $0.title == "View" }) else { return }
        for item in items[..<filter] where item.title == "View" && !item.isHidden {
            item.isHidden = true
        }
    }
}
