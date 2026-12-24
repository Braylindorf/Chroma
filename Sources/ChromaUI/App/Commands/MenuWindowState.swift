// What the menus show that nothing observable says. AppKit keeps keyboard focus, full screen and the tab bar out of
// observation, and the inline type editor and the tools keep their own state. SwiftUI rebuilds a menu only after
// something it observed changed, so a menu that read them directly would go on showing the answer from its last rebuild.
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

    /// Whether typing goes to text (`TextResponder`), and what that text can do.
    private(set) var isEditingText = false
    private(set) var textActions = TextActions()
    /// Undo has an unfinished tool edit to cancel and no history step to take back. False whenever there is a step,
    /// so a stroke in a document with history doesn't rebuild the Edit menu.
    private(set) var hasEditToCancel = false
    /// The target whose queued edits can supply a selection before a command runs.
    private(set) var pendingSelectionMatch: UUID?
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
        let actions = TextResponder.actions
        if actions != textActions { textActions = actions }
        let target = commandTarget(AppModel.shared.activeSession)
        let pending = target.map { !$0.undoRedo.canUndo && $0.activeTool.hasPendingState } ?? false
        if pending != hasEditToCancel { hasEditToCancel = pending }
        let matching = target?.pendingTool(for: .quickSelection) != nil || target?.pendingTool(for: .magicWand) != nil
        let selecting = matching || target?.releasedSelectionTool != nil ? target?.id : nil
        if selecting != pendingSelectionMatch { pendingSelectionMatch = selecting }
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
