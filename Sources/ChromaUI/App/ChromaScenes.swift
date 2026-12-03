// App scenes: the start window and one window per document (native tabs work).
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
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commands { ChromaCommands(app: app) }

        WindowGroup("Document", id: SceneID.document, for: UUID.self) { $sessionID in
            DocumentWindowRoot(sessionID: $sessionID)
                .environment(app)
        }
        .defaultSize(width: 1440, height: 900)
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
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

    func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow, dismiss = dismissWindow
            app.openStartWindow = { open(id: SceneID.start) }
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
            w.tabbingMode = .preferred
            w.collectionBehavior.insert(.fullScreenPrimary)
            // Open documents as tabs: join the current document window's tab group.
            let asTabs = UserDefaults.standard.object(forKey: "chroma.openDocumentsAsTabs") as? Bool ?? true
            if asTabs, (w.tabbedWindows?.count ?? 1) <= 1,
               let anchor = (NSApp.mainWindow.flatMap { m in SessionWindows.shared.documentWindows.first { $0.1 === m }?.1 })
                   ?? SessionWindows.shared.documentWindows.first(where: { $0.1 !== w && $0.1.isVisible })?.1,
               anchor !== w {
                anchor.addTabbedWindow(w, ordered: .above)
                w.makeKeyAndOrderFront(nil)
            } else if (w.tabbedWindows?.count ?? 1) <= 1 {
                fillScreen(w)
            }
            SessionWindows.shared.register(w, for: s)
            apply()
            AppModel.shared.closeStartWindow?()
        }

        /// A new document window (not a tab in an existing one) opens filling the screen's usable area.
        /// `chroma.openDocumentsFillScreen = false` keeps the default size.
        private func fillScreen(_ w: NSWindow) {
            guard UserDefaults.standard.object(forKey: "chroma.openDocumentsFillScreen") as? Bool ?? true,
                  !w.styleMask.contains(.fullScreen) else { return }
            let place = { [weak w] in
                guard let w, let screen = w.screen ?? NSScreen.main, !w.styleMask.contains(.fullScreen) else { return }
                if w.frame != screen.visibleFrame { w.setFrame(screen.visibleFrame, display: true) }
            }
            place()
            // SwiftUI may still size the new window from `defaultSize` after it joins the hierarchy.
            DispatchQueue.main.async { MainActor.assumeIsolated { place() } }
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
