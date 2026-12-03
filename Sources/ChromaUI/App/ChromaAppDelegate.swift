// Finder / Dock opens, reopen, and quitting with unsaved documents.
import AppKit

@MainActor
public final class ChromaAppDelegate: NSObject, NSApplicationDelegate {
    override public init() { super.init() }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        Self.applyAppearanceOverride()
        AppModel.shared.colorPanel = ColorPanelPreferences(defaults: .standard)
    }

    /// Diagnostics: `CHROMA_APPEARANCE=dark|light` (or `-ChromaAppearance dark|light`) forces the app's
    /// appearance for screenshots and contrast checks, without touching the system setting.
    static func applyAppearanceOverride() {
        let value = ProcessInfo.processInfo.environment["CHROMA_APPEARANCE"] ?? UserDefaults.standard.string(forKey: "ChromaAppearance")
        switch value?.lowercased() {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        TextEditingKeys.install()
        DispatchQueue.main.async { MenuRefresher.install() }
        DispatchQueue.main.async { MainMenuOrder.install() }
        DispatchQueue.main.async { UndoMenuTitles.install() }
        ResponsivenessProbe.startIfRequested()
        #if DEBUG
        ShellSelfTest.startIfRequested()
        #endif
    }

    /// Files opened from Finder, dropped on the Dock icon, or passed by `open`.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { DocumentActions.open(url, app: .shared) }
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

    private var waitingForWrites = false

    func terminationDecision(sessions: @escaping () -> [EditorSession],
                             review: @escaping ([EditorSession], @escaping (Bool) -> Void) -> NSApplication.TerminateReply,
                             reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if waitingForWrites { return .terminateLater }
        for session in sessions() {
            session.endPendingToolEdits()
        }
        if DocumentActions.hasPendingWrites {
            waitingForWrites = true
            Task {
                await DocumentActions.waitForWrites()
                waitingForWrites = false
                // Finishing a saved snapshot can make a session dirty again after Undo.
                let decision = terminationDecision(sessions: sessions, review: review, reply: reply)
                if decision != .terminateLater { reply(decision == .terminateNow) }
            }
            return .terminateLater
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
