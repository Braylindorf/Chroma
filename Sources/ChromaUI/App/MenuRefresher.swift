// Keeps SwiftUI's menu items current for keyboard shortcuts. SwiftUI re-evaluates `Commands` lazily (when a
// menu opens), so a shortcut could act on stale enabled state (e.g. ⌘Z still disabled right after the first
// edit). Menus that open update themselves; shortcuts are the only path that reads items without opening a
// menu.
//
// Refresh before dispatching a key equivalent if MenuState changed since the last refresh.
// This keeps top-level menu updates off the stroke and slider commit paths.
import AppKit
import Observation

@MainActor
enum MenuRefresher {
    private static var last: MenuState?
    private static var needsAnotherPass = false
    private static var monitor: Any?
    /// Number of menu refreshes so far (diagnostics and tests).
    private(set) static var refreshCount = 0

    static func install() {
        guard monitor == nil else { return }
        // Local monitors run before the event reaches the menu bar's key-equivalent handling.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if mayBeKeyEquivalent(e) { refreshIfNeeded() }
            return e
        }
    }

    /// ⌘/⌃ chords and function keys (⇧F5 Fill) can trigger menu items; plain typing can't.
    static func mayBeKeyEquivalent(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) { return true }
        guard let key = e.charactersIgnoringModifiers?.unicodeScalars.first?.value else { return false }
        return (UInt32(NSF1FunctionKey)...UInt32(NSF35FunctionKey)).contains(key)
    }

    /// Brings the menus up to date if anything they show changed since the last refresh. SwiftUI rebuilds its side
    /// a run-loop turn after a change, so a refresh in the same turn can still get the old items: the call after
    /// a changed state refreshes too.
    static func refreshIfNeeded() {
        let state = MenuState(AppModel.shared)
        guard state != last || needsAnotherPass else { return }
        needsAnotherPass = state != last
        last = state
        refreshNow()
    }

    static func refreshNow() {
        guard let main = NSApp.mainMenu else { return }
        refreshCount += 1
        let signpost = PerfSignpost.panels.beginInterval("menuRefresh", id: PerfSignpost.panels.makeSignpostID())
        defer { PerfSignpost.panels.endInterval("menuRefresh", signpost) }
        for item in main.items {
            guard let menu = item.submenu else { continue }
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
        }
        // The key that asked for this refresh is matched next, so Minimize can't have Curves' ⌘M back by then.
        MainMenu.enforce()
    }
}
