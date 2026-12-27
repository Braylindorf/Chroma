// Finder / Dock opens, reopen, and quitting with unsaved documents.
import AppKit

@MainActor
public final class ChromaAppDelegate: NSObject, NSApplicationDelegate {
    override public init() { super.init() }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        Self.install(GeneralPreferences(defaults: .standard, environment: ProcessInfo.processInfo.environment,
                                        launchArguments: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)),
                     in: .shared, appearanceOf: NSApp)
        AppModel.shared.colorPanel = ColorPanelPreferences(defaults: .standard)
    }

    /// Makes `preferences` the app's and gives `target` (the app, so every window) their appearance as it changes.
    static func install(_ preferences: GeneralPreferences, in app: AppModel, appearanceOf target: any NSAppearanceCustomization) {
        app.preferences = preferences
        target.appearance = preferences.appearance.nsAppearance
        preferences.onAppearanceChange = { [weak target] in target?.appearance = $0.nsAppearance }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        TextEditingKeys.install()
        DispatchQueue.main.async { MenuRefresher.install() }
        DispatchQueue.main.async { MainMenu.install() }
        DispatchQueue.main.async { UndoMenuTitles.install() }
        ResponsivenessProbe.startIfRequested()
        #if DEBUG
        ShellSelfTest.startIfRequested()
        #endif
    }

    /// Files opened from Finder, dropped on the Dock icon, or passed by `open`.
    public func application(_ application: NSApplication, open urls: [URL]) {
        DocumentActions.open(urls, app: .shared)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let s = AppModel.shared.sessions.first { AppModel.shared.showWindow(s.id) } else { AppModel.shared.openStartWindow?() }
        }
        return false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationDecision(sessions: { AppModel.shared.sessions }, review: Self.reviewChanges,
                            reply: { sender.reply(toApplicationShouldTerminate: $0) })
    }

    private var isWaiting = false

    func terminationDecision(sessions: @escaping () -> [EditorSession],
                             review: @escaping ([EditorSession], @escaping (Bool) -> Void) -> NSApplication.TerminateReply,
                             reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if isWaiting { return .terminateLater }
        /// Finishes `work` without holding the main thread, then looks at the sessions again. False from `work` calls the quit off.
        func wait(for work: @escaping () async -> Bool) -> NSApplication.TerminateReply {
            isWaiting = true
            Task {
                let goesOn = await work()
                isWaiting = false
                guard goesOn else { reply(false); return }
                // Finishing a saved snapshot can make a session dirty again after Undo, and a finished edit always does.
                let decision = terminationDecision(sessions: sessions, review: review, reply: reply)
                if decision != .terminateLater { reply(decision == .terminateNow) }
            }
            return .terminateLater
        }
        for session in sessions() {
            session.endPendingToolEdits()
        }
        let busy = sessions().filter { $0.runningEdit != nil }
        if !busy.isEmpty {
            return wait {
                for session in busy {
                    guard await DocumentActions.finishRunningEdit(of: session) else { return false }
                }
                return true
            }
        }
        if DocumentActions.hasPendingWrites {
            return wait {
                await DocumentActions.waitForWrites()
                return true
            }
        }
        let dirty = sessions().filter(\.isDirty)
        guard !dirty.isEmpty else { return .terminateNow }
        let finish: (Bool) -> Void = { allow in
            guard allow, DocumentActions.hasPendingWrites else { reply(allow); return }
            Task { await DocumentActions.waitForWrites(); reply(true) }
        }
        let decision = review(dirty, finish)
        if decision == .terminateNow, DocumentActions.hasPendingWrites {
            finish(true)
            return .terminateLater
        }
        return decision
    }

    private static func reviewChanges(_ dirty: [EditorSession], reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if dirty.count == 1, let s = dirty.first, let w = SessionWindows.shared.window(for: s) {
            DocumentActions.confirmClose(s, in: w, proceed: reply)
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = "You have \(dirty.count) Chroma documents with unsaved changes. Do you want to review these changes before quitting?"
        alert.informativeText = "If you don't review your documents, all your changes will be lost."
        alert.addButton(withTitle: "Review Changes…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Changes")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // Each window asks in turn; quitting resumes when the user chooses Quit again.
            for s in dirty { SessionWindows.shared.window(for: s)?.performClose(nil) }
            return .terminateCancel
        case .alertThirdButtonReturn: return .terminateNow
        default: return .terminateCancel
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
