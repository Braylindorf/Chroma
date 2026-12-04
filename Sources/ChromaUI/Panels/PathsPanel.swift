// Paths panel: the path list (AppKit, `PathsPanelList.swift`) and the footer buttons, with the
// panel menu at the end of the footer.
//
// Observation: the panel body reads nothing; the list follows `session.pathRows` through its listener and the
// footer reads `session.pathAvailability` (the paths summary and `menuFacts`), so a brush stroke re-renders
// neither.
import ChromaCore
import ChromaTools
import SwiftUI

public struct PathsPanel: View {
    @Environment(EditorSession.self) private var session
    @State private var bridge = PathsListBridge()
    public init() {}

    public var body: some View {
        let _ = PerfSignpost.panels.emitEvent("PathsPanel.body")
        VStack(spacing: 0) {
            PathsList(session: session, bridge: bridge)
            Rectangle().fill(Theme.line).frame(height: 1)
            PathsFooter(bridge: bridge)
                .padding(.horizontal, Theme.space1)
                .padding(.vertical, Theme.space1)
        }
        .background(Theme.surface)
    }
}

/// Fill, Stroke, Load as Selection, Make Work Path, Add Mask, New Path, Delete and the panel menu. Each button
/// is disabled with its reason as the help tag; ⌥-click opens the command's dialog where it has one.
private struct PathsFooter: View {
    let bridge: PathsListBridge
    @Environment(EditorSession.self) private var session

    var body: some View {
        let a = session.pathAvailability
        let strokeTool = session.pathStrokeTool
        HStack(spacing: Theme.space1) {
            footerButton("circle.fill", "Fill path with foreground color", reason: a.fill, optionHint: true) {
                if ClickModifiers.option { session.openPathDialog(.fill) } else { session.fillActivePathWithForeground() }
            }
            footerButton("circle", "Stroke path with \(strokeTool.displayName.lowercased())", reason: a.stroke(with: strokeTool),
                         optionHint: true) {
                if ClickModifiers.option { session.openPathDialog(.stroke) } else { session.strokeActivePath(with: strokeTool) }
            }
            footerButton("circle.dashed", "Load path as a selection", reason: a.makeSelection, optionHint: true) {
                if ClickModifiers.option { session.openPathDialog(.makeSelection) } else { session.loadActivePathAsSelection() }
            }
            footerButton("point.bottomleft.forward.to.point.topright.scurvepath", "Make work path from selection",
                         reason: a.makeWorkPath, optionHint: true) {
                if ClickModifiers.option { session.openPathDialog(.makeWorkPath) } else { session.makeWorkPathFromSelection() }
            }
            footerButton("circle.rectangle.filled.pattern.diagonalline", "Add a vector mask", reason: a.vectorMask) {
                session.addVectorMaskFromPath()
            }
            Spacer(minLength: Theme.space1)
            footerButton("plus.square", "Create new path", reason: nil) {
                session.newPath()
                if ClickModifiers.option { bridge.controller?.beginRename(session.pathRows.summary.activeID) }
            }
            footerButton("trash", "Delete current path", reason: a.delete) { session.deleteActivePath() }
            Menu {
                let rename: @MainActor (UUID?) -> Void = { [bridge] id in bridge.controller?.beginRename(id) }
                ForEach(Array(PathsMenu.items(session, rename: rename).enumerated()), id: \.offset) { _, item in
                    if item.separatorBefore { Divider() }
                    Button(item.title, action: item.action).disabledMenuItem(because: item.reason).keepsHelpInMenuWithHelp()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(ChromaIconButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Paths panel menu")
            .accessibilityLabel("Paths panel menu")
        }
    }

    private func footerButton(_ symbol: String, _ label: String, reason: String?, optionHint: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(ChromaIconButtonStyle())
            .accessibilityLabel(label)
            .disabled(because: reason)
            .help(reason ?? (optionHint ? "\(label). ⌥-click for options." : label))
    }
}
