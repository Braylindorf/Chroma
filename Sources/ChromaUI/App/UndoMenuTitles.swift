// Edit ▸ Undo/Redo titles ("Undo Opacity", "Redo Brush").
//
// The SwiftUI command builder observes Undo/Redo availability. Set the action names on the AppKit
// items when the history summary changes and when SwiftUI updates the items.
import AppKit
import Observation

@MainActor
enum UndoMenuTitles {
    private static var observers: [any NSObjectProtocol] = []

    static func install() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didBeginTrackingNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { apply() }
            })
        }
        track()
    }

    /// Re-applies the titles whenever the menu target's history summary (or the target itself) changes.
    private static func track() {
        withObservationTracking {
            _ = commandTarget(AppModel.shared.activeSession)?.historySummary
        } onChange: {
            DispatchQueue.main.async { MainActor.assumeIsolated { apply(); track() } }
        }
        apply()
    }

    /// The titles the Undo and Redo items should show now.
    static func titles() -> (undo: String, redo: String) {
        let h = commandTarget(AppModel.shared.activeSession)?.historySummary
        return (h?.undoName.map { "Undo \($0)" } ?? "Undo", h?.redoName.map { "Redo \($0)" } ?? "Redo")
    }

    static func apply() {
        guard let edit = NSApp.mainMenu?.items.first(where: { $0.title == "Edit" })?.submenu else { return }
        let t = titles()
        for item in edit.items where item.keyEquivalent.lowercased() == "z" {
            let redo = item.keyEquivalentModifierMask.contains(.shift) || item.keyEquivalent == "Z"
            let title = redo ? t.redo : t.undo
            if item.title != title { item.title = title }
        }
    }
}
