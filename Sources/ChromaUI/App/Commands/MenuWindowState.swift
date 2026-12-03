// What the menus show about windows. AppKit keeps keyboard focus, full screen and the tab bar out of observation,
// and SwiftUI rebuilds a menu only after something it observed changed, so a menu that read them directly would
// go on showing the answer from its last rebuild.
import AppKit
import Observation

@MainActor @Observable
final class MenuWindowState {
    static let shared = MenuWindowState()

    /// The front document's window.
    struct DocumentWindow: Equatable {
        var isFullScreen = false
        var showsTabBar = false
        /// AppKit keeps the tab bar up while the window has several tabs.
        var hasSeveralTabs = false
    }

    /// Whether typing goes to a text field (`TextResponder`).
    private(set) var isEditingText = false
    private(set) var documentWindow = DocumentWindow()

    private init() {
        // `didUpdate` follows every event the app handles, so it catches each way these can change. It costs a few
        // property reads, and a menu rebuilds only when an answer differs.
        for name in [NSApplication.didUpdateNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MenuWindowState.shared.update() }
            }
        }
        update()
    }

    private func update() {
        guard NSApp != nil else { return }
        let editing = TextResponder.isActive
        if editing != isEditingText { isEditingText = editing }
        var state = DocumentWindow()
        if let window = AppModel.shared.activeSession.flatMap(SessionWindows.shared.window(for:)) {
            state.isFullScreen = window.styleMask.contains(.fullScreen)
            if let tabs = window.tabGroup {
                state.showsTabBar = tabs.isTabBarVisible
                state.hasSeveralTabs = tabs.windows.count > 1
            }
        }
        if state != documentWindow { documentWindow = state }
    }
}
