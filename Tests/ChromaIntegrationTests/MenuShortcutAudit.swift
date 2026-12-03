import AppKit
@testable import ChromaUI
import Testing

/// Compares Help ▸ Keyboard Shortcuts with the running app's menu bar, which it reads on its own. For tests that run an
/// app in a child process.
@MainActor enum MenuShortcutAudit {
    static var list: [ShortcutEntry] { ShortcutCatalog.menuItems(in: NSApp.mainMenu) }

    /// Every menu item and what it shows.
    static var everything: [String] {
        items(includingHidden: true).map { _, _, item in
            "\(ObjectIdentifier(item)) \(item.title) \(keys(item)) \(item.isEnabled) \(item.isHidden) \(item.state.rawValue) \(item.toolTip ?? "")"
        }
    }

    static func run(_ state: String) {
        let real = items(includingHidden: false).filter { !$0.item.keyEquivalent.isEmpty }
        #expect(real.count > 50, "\(state): the menus are built")
        let shown = real.map { "\($0.section): \(title($0.item.title)) \(keys($0.item))" }.sorted()
        // The submenu in front of an unclear name is checked by name in the tests that use this.
        let listed = list.map { "\($0.section): \($0.name.components(separatedBy: " ▸ ").last ?? "") \($0.keys)" }.sorted()
        #expect(Set(shown).subtracting(listed).sorted() == [], "\(state): shortcuts in the menus that aren't listed")
        #expect(Set(listed).subtracting(shown).sorted() == [], "\(state): listed shortcuts that no menu has")
        #expect(listed == shown, "\(state): each item once")

        // A key held in any state counts: of two items with one shortcut, AppKit can leave the key off either.
        // Its own View menu is hidden, and its items still hold their keys.
        for (_, path, item) in items(includingHidden: true) where !item.keyEquivalent.isEmpty { owners[keys(item), default: []].insert(path) }
        let shared = owners.filter { $0.value.count > 1 && $0.value != knownClashes[$0.key] }.map { "\($0.key): \($0.value.sorted())" }
        #expect(shared == [], "\(state): items that share a shortcut")
    }

    /// The items seen holding each shortcut, over every `run` in this process.
    private static var owners: [String: Set<String>] = [:]
    /// Curves has the shortcut macOS gives Minimize. Whichever item AppKit enables first keeps it.
    static let knownClashes: [String: Set<String>] = ["⌘M": ["Image ▸ Adjustments ▸ Curves", "Window ▸ Minimize"]]
    /// The known clashes no `run` came across, which have to leave `knownClashes`.
    static var clashesNotSeen: [String] { knownClashes.filter { owners[$0.key] != $0.value }.keys.sorted() }

    private static func items(includingHidden: Bool) -> [(section: String, path: String, item: NSMenuItem)] {
        var found: [(section: String, path: String, item: NSMenuItem)] = []
        func visit(_ item: NSMenuItem, _ section: String, _ path: String) {
            guard includingHidden || !item.isHidden, !item.isSeparatorItem else { return }
            if let menu = item.submenu { menu.items.forEach { visit($0, section, path + " ▸ " + title($0.title)) } } else { found.append((section, path, item)) }
        }
        for (i, top) in (NSApp.mainMenu?.items ?? []).enumerated() { visit(top, i == 0 ? "Chroma" : top.title, top.title) }
        return found
    }

    private static func title(_ title: String) -> String {
        if title.hasPrefix("Undo") { return "Undo" }
        if title.hasPrefix("Redo") { return "Redo" }
        if title.hasPrefix("Last Filter") { return "Last Filter" }
        if title == "Create Clipping Mask" || title == "Release Clipping Mask" { return "Create or Release Clipping Mask" }
        return title.replacingOccurrences(of: "…", with: "")
    }

    private static func keys(_ item: NSMenuItem) -> String {
        guard let key = item.keyEquivalent.unicodeScalars.first else { return "" }
        let flags = item.keyEquivalentModifierMask
        var text = flags.contains(.function) ? "fn " : ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) || key.properties.isUppercase { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        switch Int(key.value) {
        case 0x1B: return text + "⎋"
        case NSF1FunctionKey...NSF12FunctionKey: return text + "F\(Int(key.value) - NSF1FunctionKey + 1)"
        case 0x20: return text + "Space"
        // The Dictation key.
        case 0x1F3A4: return text + "🎤"
        case 0x21...0x7E: return text + String(key).uppercased()
        default: return text + "unknown \(key.value)"
        }
    }
}
