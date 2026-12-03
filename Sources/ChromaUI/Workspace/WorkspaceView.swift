// A document window's layout: options bar on top, tool palette left, the canvas in the middle, the panel dock
// right and the status bar at the bottom. Tab hides the panels.
import ChromaCore
import SwiftUI

struct WorkspaceView: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var session = session
        let showPanels = !session.panelsHidden
        VStack(spacing: 0) {
            if showPanels {
                OptionsBar()
                HLine()
            }
            HStack(spacing: 0) {
                if showPanels {
                    ToolPalette()
                    VLine()
                }
                CanvasView(session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.stage)
                    .accessibilityLabel("Canvas")
                if showPanels && !session.dockHidden {
                    PanelDock()
                }
            }
            HLine()
            StatusBar()
        }
        .background(Theme.bg)
        .frame(minWidth: 900, minHeight: 600)
        .sheet(item: $session.activeDialog) { request in
            DialogHost(request: request)
                .environment(session)
                .environment(app)
        }
    }
}

private struct HLine: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

private struct VLine: View {
    var body: some View { Rectangle().fill(Theme.line).frame(width: 1) }
}
