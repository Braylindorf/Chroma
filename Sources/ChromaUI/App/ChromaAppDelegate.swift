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
        terminationDecision(for: .shared, review: Self.reviewChanges,
                            reply: { sender.reply(toApplicationShouldTerminate: $0) })
    }

    private var isWaiting = false

    /// Goes over every document until none is left to ask about. A save, an edit that was still running or a window that
    /// lost its file can each bring up another one while the person answers. `discarded` holds the documents they chose
    /// not to save, as they were then. Such a document comes up again only when it changed. A save or an export that
    /// fails after `failures` were counted calls the quit off, so the person sees why.
    func terminationDecision(for app: AppModel,
                             review: @escaping ([EditorSession], @escaping (Bool) -> Void) -> NSApplication.TerminateReply,
                             discarded: [UUID: EditorSession.EditState] = [:], failures: Int? = nil,
                             checked: [UUID: DocumentActions.ClosingFile] = [:],
                             reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if isWaiting { return .terminateLater }
        let failures = failures ?? app.failedWrites
        // A PSD can end without writing while its owner chooses a PSB destination.
        // A Quit waiting on that PSD must leave the question on screen, even for a clean document.
        guard failures == app.failedWrites, app.psbQuestions.isEmpty else { return .terminateCancel }
        func goOn(discarding more: [UUID: EditorSession.EditState] = [:],
                  checked: [UUID: DocumentActions.ClosingFile] = [:]) -> NSApplication.TerminateReply {
            terminationDecision(for: app, review: review, discarded: discarded.merging(more) { $1 }, failures: failures,
                                checked: checked, reply: reply)
        }
        func finish(_ decision: NSApplication.TerminateReply) {
            if decision != .terminateLater { reply(decision == .terminateNow) }
        }
        /// Finishes `work` without holding the main thread, then looks at the sessions again. False from `work` calls the quit off.
        func wait(checked: [UUID: DocumentActions.ClosingFile] = [:], for work: @escaping () async -> Bool) -> NSApplication.TerminateReply {
            isWaiting = true
            Task {
                let goesOn = await work()
                isWaiting = false
                // Finishing a saved snapshot can make a session dirty again after Undo, and a finished edit always does.
                finish(goesOn ? goOn(checked: checked) : .terminateCancel)
            }
            return .terminateLater
        }
        for session in app.sessions {
            session.endPendingToolEdits()
        }
        let busy = app.sessions.filter { $0.runningEdit != nil }
        if !busy.isEmpty {
            return wait {
                for session in busy {
                    guard await DocumentActions.finishRunningEdit(of: session) else { return false }
                }
                return true
            }
        }
        if DocumentActions.hasPendingWrites(in: app) {
            return wait { await DocumentActions.finishWrites(in: app) }
        }
        let files = app.sessions.compactMap { DocumentActions.ClosingFile($0, after: checked[$0.id]) }
        if !files.isEmpty {
            var next = checked
            for file in files { next[file.session.id] = file }
            return wait(checked: next) {
                await DocumentActions.ClosingFile.check(files)
                return true
            }
        }
        let dirty = app.sessions.filter { $0.isDirty && discarded[$0.id] != $0.editState }
        guard !dirty.isEmpty else { return .terminateNow }
        /// What the person leaves unsaved. A document they saved isn't among them.
        func unsaved() -> [UUID: EditorSession.EditState] {
            Dictionary(uniqueKeysWithValues: dirty.filter(\.isDirty).map { ($0.id, $0.editState) })
        }
        let asked = unsaved()
        let decision = review(dirty) { allow in finish(allow ? goOn(discarding: unsaved()) : .terminateCancel) }
        return decision == .terminateNow ? goOn(discarding: asked) : decision
    }

    private static func reviewChanges(_ dirty: [EditorSession], reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if dirty.count == 1, let s = dirty.first, let w = SessionWindows.shared.window(for: s) {
            DocumentActions.confirmClose(s, in: w, proceed: reply)
            return .terminateLater
        }
        switch reviewAlert(dirty).runModal() {
        case .alertFirstButtonReturn:
            // Each window asks in turn; quitting resumes when the user chooses Quit again.
            for s in dirty { SessionWindows.shared.window(for: s)?.performClose(nil) }
            return .terminateCancel
        case .alertThirdButtonReturn: return .terminateNow
        default: return .terminateCancel
        }
    }

    static func reviewAlert(_ dirty: [EditorSession]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "You have \(dirty.count) Chroma documents with unsaved changes. Do you want to review these changes before quitting?"
        let missing = dirty.filter(\.fileIsMissing)
        if let first = missing.first {
            let warning = missing.count == 1 ? "“\(first.displayName)” was moved or deleted." : "\(missing.count) files were moved or deleted."
            alert.informativeText = warning + " Review your documents before quitting to avoid losing the only copy."
        } else {
            alert.informativeText = "If you don't review your documents, all your changes will be lost."
        }
        alert.addButton(withTitle: "Review Changes…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Changes")
        return alert
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
