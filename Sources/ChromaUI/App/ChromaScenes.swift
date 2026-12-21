// App scenes: the start window, one window per document (native tabs work) and Settings.
import AppKit
import ChromaCore
import ChromaTools
import Observation
import SwiftUI

public struct ChromaScenes: Scene {
    @State private var app = AppModel.shared
    public init() {}

    public var body: some Scene {
        Window("Welcome to Chroma", id: SceneID.start) {
            StartView()
                .environment(app)
                .background(StartWindowPlacement())
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(StartWindowPlacement.size)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)

        WindowGroup("Document", id: SceneID.document, for: UUID.self) { $sessionID in
            DocumentWindowRoot(sessionID: $sessionID)
                .environment(app)
        }
        .defaultSize(width: 1440, height: 900)
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        // A document group adds File items of its own, which replace the commands of any scene before it.
        .commands { ChromaCommands(app: app) }

        SettingsScene(app: app)
    }
}

enum SceneID {
    static let start = "start"
    static let document = "document"
}

/// Installs the hooks models use to open and close windows. Any live window can provide them.
struct WindowHooks: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow, dismiss = dismissWindow, settings = openSettings
            app.openSettingsWindow = { settings() }
            app.openStartWindow = {
                // A singleton window can stay attached while hidden. Presenting a sheet on
                // an already visible Start must leave the user's current size alone.
                let start = StartWindowPlacement.current
                let wasVisible = start?.isVisible == true
                open(id: SceneID.start)
                if let start, !wasVisible { placeWindow(start, fill: AppModel.shared.preferences.fillsScreen) }
            }
            app.closeStartWindow = { dismiss(id: SceneID.start) }
            app.openWindow = { open(value: $0) }
        }
    }
}

struct DocumentWindowRoot: View {
    @Binding var sessionID: UUID?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let id = sessionID, let s = app.session(id) {
                WorkspaceView()
                    .environment(s)
                    .focusedSceneValue(s)
                    .navigationTitle(s.displayName)
                    // The title bar never draws its own fill: the options bar's surface shows through it, so
                    // the two stay one flush band. Left automatic, macOS switches the fill on and off with
                    // whatever sits under the title bar, and the band changes shade between tools.
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                    .background(WindowBridge(session: s))
            } else {
                // A stale or empty window (New Window, a closed document): nothing to show.
                Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
            }
        }
        .modifier(WindowHooks())
    }
}

/// SwiftUI can reuse Start's last frame when it returns after closing a document.
/// Read the same preference as a document window, once per presentation.
private struct StartWindowPlacement: NSViewRepresentable {
    static let size = CGSize(width: 1180, height: 780)
    static weak var current: NSWindow?

    func makeNSView(context: Context) -> PlacementView { PlacementView() }
    func updateNSView(_ view: PlacementView, context: Context) {}

    final class PlacementView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            StartWindowPlacement.current = window
            window.tabbingMode = .disallowed
            placeWindow(window, fill: AppModel.shared.preferences.fillsScreen)
        }
    }
}

private func placeWindow(_ window: NSWindow, fill: Bool) {
    let place = { [weak window] in
        guard let window, let screen = window.screen ?? NSScreen.main, !window.styleMask.contains(.fullScreen) else { return }
        var frame = screen.visibleFrame
        if !fill {
            // Preserve a custom window size, but don't restore a maximized frame after opting out.
            guard window.frame == frame else { return }
            let w = min(frame.width, StartWindowPlacement.size.width)
            let h = min(frame.height, StartWindowPlacement.size.height)
            frame = frame.insetBy(dx: (frame.width - w) / 2, dy: (frame.height - h) / 2)
        }
        if window.frame != frame { window.setFrame(frame, display: true) }
    }
    place()
    // SwiftUI may still size the new window from `defaultSize` after it joins the hierarchy.
    DispatchQueue.main.async { MainActor.assumeIsolated { place() } }
}

/// Connects the SwiftUI window to AppKit: close guard, edited dot, proxy icon, tab grouping.
///
/// Observing the edited dot and proxy URL here lets AppKit update the titlebar without invalidating
/// the window's root SwiftUI view.
struct WindowBridge: NSViewRepresentable {
    let session: EditorSession

    func makeNSView(context: Context) -> BridgeView { BridgeView() }
    func updateNSView(_ v: BridgeView, context: Context) {
        if v.session !== session {
            v.session = session
            v.follow()
        }
    }

    final class BridgeView: NSView {
        weak var session: EditorSession?
        private var generation = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, let s = session else { return }
            w.tabbingIdentifier = "chroma.document"
            w.collectionBehavior.insert(.fullScreenPrimary)
            let prefs = AppModel.shared.preferences
            // A window that prefers tabs joins the others whenever it comes back on screen, so one opened apart doesn't.
            w.tabbingMode = prefs.opensDocumentsAsTabs ? .preferred : .automatic
            let anchor = (NSApp.mainWindow.flatMap { m in SessionWindows.shared.documentWindows.first { $0.1 === m }?.1 })
                ?? SessionWindows.shared.documentWindows.first(where: { $0.1 !== w && $0.1.isVisible })?.1
            switch DocumentWindowPlacement.choose(asTabs: prefs.opensDocumentsAsTabs, fillsScreen: prefs.fillsScreen,
                                                  isInTabGroup: (w.tabbedWindows?.count ?? 1) > 1,
                                                  hasDocumentWindow: anchor != nil && anchor !== w,
                                                  isFullScreen: w.styleMask.contains(.fullScreen)) {
            case .tab:
                anchor?.addTabbedWindow(w, ordered: .above)
                w.makeKeyAndOrderFront(nil)
            case .fillScreen: placeWindow(w, fill: true)
            case .unchanged: break
            }
            SessionWindows.shared.register(w, for: s)
            apply()
            AppModel.shared.closeStartWindow?()
        }

        /// Applies the session's edited state and URL now and whenever they change.
        func follow() {
            generation += 1
            track(generation)
        }

        private func track(_ g: Int) {
            guard g == generation, let s = session else { return }
            withObservationTracking {
                _ = s.isDirty
                _ = s.fileURL
            } onChange: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(); self?.track(g) } }
            }
            apply()
        }

        func apply() {
            guard let w = window, let s = session else { return }
            if w.isDocumentEdited != s.isDirty { w.isDocumentEdited = s.isDirty }
            if w.representedURL != s.fileURL { w.representedURL = s.fileURL }
        }
    }
}
