// The Start window hosts the library and File ▸ New while no document is open.
import AppKit
import SwiftUI

enum RecentsLayout: String { case grid, list }

enum StartSelection: Hashable {
    case home
    case recent
    case templates
    case project(UUID)

    init(stored: String) {
        switch stored {
        case "recentFiles": self = .recent
        case "templates": self = .templates
        default: self = UUID(uuidString: stored).map(Self.project) ?? .home
        }
    }

    var stored: String {
        switch self {
        case .home: "recent" // The original landing page.
        case .recent: "recentFiles"
        case .templates: "templates"
        case .project(let id): id.uuidString
        }
    }
}

struct StartView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage("chroma.start.selection") private var selectionRaw = StartSelection.home.stored
    @State private var startingTemplate: StartTemplate?
    @State private var renamingProject: UUID?
    @State private var renameText = ""
    @State private var pendingDeleteProject: Project?
    @State private var targeted = false
    /// Keep Undo available when switching away from Recent and back.
    @State private var clearedRecents: [URL]?
    private let library = ProjectLibrary.shared
    private let recents: RecentDocuments

    init(recents: RecentDocuments = .shared) { self.recents = recents }

    private var selection: StartSelection {
        let s = StartSelection(stored: selectionRaw)
        if case .project(let id) = s, library.project(id) == nil { return .home }
        return s
    }

    var body: some View {
        @Bindable var host = app.startSession
        HStack(spacing: 0) {
            sidebar
                .padding(Theme.space4)
                .frame(width: 232)
                .background(Theme.surface)
            Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea()
            GeometryReader { proxy in
                let inset = max(proxy.size.width < 920 ? Theme.space5 : Theme.space6, (proxy.size.width - 1560) / 2)
                switch selection {
                case .home, .recent:
                    StartRecents(recents: recents, home: selection == .home, width: proxy.size.width - 2 * inset,
                                 browse: { selectionRaw = StartSelection.templates.stored }, choose: choose,
                                 newProject: { newProject(adding: [$0]) }, clearedRecents: $clearedRecents)
                        .padding(.horizontal, inset).padding(.vertical, Theme.space5)
                case .templates:
                    StartTemplates(choose: choose)
                        .padding(.horizontal, inset).padding(.vertical, Theme.space5)
                case .project(let id):
                    // A drop in the margins still belongs to this project.
                    ProjectPane(projectID: id, inset: inset).id(id)
                }
            }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: Theme.radiusBox)
                        .strokeBorder(Theme.accent, lineWidth: 2).padding(Theme.space1)
                        .allowsHitTesting(false)
                }
            }
        }
        .foregroundStyle(Theme.fg)
        .background(Theme.bg)
        .frame(minWidth: NewDocumentDialog.minSize.width, minHeight: NewDocumentDialog.minSize.height)
        .dropDestination(for: URL.self) { urls, _ in
            DocumentActions.openFirstPictures(urls, app: app)
            return !urls.isEmpty
        } isTargeted: { targeted = $0 }
        .sheet(item: $host.activeDialog, onDismiss: { startingTemplate = nil }) { [startingTemplate] request in
            DialogHost(request: request, startingTemplate: startingTemplate)
                .environment(app.startSession)
                .environment(app)
        }
        .confirmationDialog(deleteProjectTitle,
                            isPresented: Binding(get: { pendingDeleteProject != nil }, set: { if !$0 { pendingDeleteProject = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Project", role: .destructive) {
                if let p = pendingDeleteProject { deleteProject(p.id) }
                pendingDeleteProject = nil
            }
            Button("Cancel", role: .cancel) { pendingDeleteProject = nil }
        } message: {
            Text("Its folders and document links go too. The documents stay on disk.")
        }
        .modifier(WindowHooks())
        .task(id: clearedRecents) {
            guard clearedRecents != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            clearedRecents = nil
        }
        .onChange(of: app.sessions.count) { _, n in
            if n > 0 { dismissWindow(id: SceneID.start) }
        }
    }

    private func choose(_ preset: StartTemplate) {
        startingTemplate = preset
        app.startSession.activeDialog = .newDocument
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Theme.space5) {
            StartBranding().padding(.leading, Theme.space1)
            VStack(spacing: Theme.space1) {
                SidebarRow(title: "Home", symbol: "house", isSelected: selection == .home) {
                    selectionRaw = StartSelection.home.stored
                }
                SidebarRow(title: "Recent", symbol: "clock", count: recents.urls.count, isSelected: selection == .recent) {
                    selectionRaw = StartSelection.recent.stored
                }
                SidebarRow(title: "Templates", symbol: "rectangle.grid.2x2", isSelected: selection == .templates) {
                    selectionRaw = StartSelection.templates.stored
                }
            }
            VStack(alignment: .leading, spacing: Theme.space1) {
                projectsHeader
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.space1) {
                            ForEach(library.sortedProjects) { p in projectRow(p) }
                            if library.projects.isEmpty {
                                SidebarRow(title: "New Project…", symbol: "folder.badge.plus") { newProject() }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: renamingProject) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Projects")
            if let message = app.openingMessage {
                HStack(spacing: Theme.space2) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(message).font(Theme.textLabel).lineLimit(2).truncationMode(.middle)
                }
                .help(message)
            }
            if let problem = library.storageProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.textLabel).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: Theme.space1) {
                if selection != .home {
                    StartActions()
                        .padding(.bottom, Theme.space3)
                }
                Divider().padding(.bottom, Theme.space2)
                SidebarRow(title: "Keyboard Shortcuts", symbol: "keyboard") { app.startSession.activeDialog = .keyboardShortcuts }
                SidebarRow(title: "Settings…", symbol: "gearshape") { app.openSettingsWindow?() }
            }
        }
    }

    private var projectsHeader: some View {
        HStack {
            Text("Projects").font(Theme.textHeading).foregroundStyle(Theme.muted).accessibilityAddTraits(.isHeader)
            Spacer()
            if !library.projects.isEmpty {
                Button { newProject() } label: { Image(systemName: "plus") }
                    .buttonStyle(ChromaIconButtonStyle())
                    .help("New Project")
                    .accessibilityLabel("New Project")
            }
        }
        .frame(height: Theme.hitMin)
        .padding(.leading, Theme.space3)
    }

    private func projectRow(_ p: Project) -> some View {
        SidebarRow(title: p.name, symbol: "rectangle.stack", count: library.fileCount(project: p.id),
                   isSelected: selection == .project(p.id),
                   drop: { drops in library.accept(drops, at: ProjectLocation(projectID: p.id, folderID: nil)) }) {
            selectionRaw = StartSelection.project(p.id).stored
        }
        .contextMenu {
            Button("Rename…") { renameText = p.name; renamingProject = p.id }
            Divider()
            Button("Delete Project…", role: .destructive) { requestDelete(p) }
        }
        .accessibilityAction(named: "Rename") { renameText = p.name; renamingProject = p.id }
        .accessibilityAction(named: "Delete Project") { requestDelete(p) }
        .popover(isPresented: Binding(get: { renamingProject == p.id }, set: { if !$0 { renamingProject = nil } }), arrowEdge: .trailing) {
            NamePrompt(title: "Rename Project", fieldLabel: "Project name", text: $renameText, actionTitle: "Rename",
                       note: nil, onCancel: { renamingProject = nil }) {
                library.renameProject(p.id, to: renameText)
                renamingProject = nil
            }
        }
    }

    private var deleteProjectTitle: String {
        guard let p = pendingDeleteProject else { return "" }
        return "Delete the project “\(p.name)”?"
    }

    private func newProject(adding urls: [URL] = []) {
        let p = library.createProject()
        if !urls.isEmpty { library.add(urls, to: ProjectLocation(projectID: p.id, folderID: nil)) }
        selectionRaw = StartSelection.project(p.id).stored
        renameText = p.name
        renamingProject = p.id
    }

    private func requestDelete(_ p: Project) {
        if library.fileCount(project: p.id) == 0 && library.folders.allSatisfy({ $0.projectID != p.id }) {
            deleteProject(p.id)
        } else {
            pendingDeleteProject = p
        }
    }

    private func deleteProject(_ id: UUID) {
        if selection == .project(id) { selectionRaw = StartSelection.home.stored }
        withAnimation(Theme.ease(Theme.dur2)) { library.deleteProject(id) }
    }
}

/// The app icon and name at the top of the Start window sidebar.
private struct StartBranding: View {
    private static let icon = Bundle.module.url(forResource: "AppIcon", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        HStack(spacing: Theme.space2) {
            Image(nsImage: Self.icon ?? NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 48, height: 48)
            Text("Chroma").font(Theme.textLargeTitle).foregroundStyle(Theme.fg)
        }
        .frame(height: 48)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chroma")
        .accessibilityAddTraits(.isHeader)
    }
}

/// A Start window sidebar row (Recent, a project): tints when selected, optionally takes drops.
private struct SidebarRow: View {
    let title: String
    let symbol: String
    var count: Int? = nil
    var isSelected = false
    var drop: (([StartDropItem]) -> Bool)? = nil
    let action: () -> Void
    @State private var hovering = false
    @State private var targeted = false

    var body: some View {
        let row = Button(action: action) {
            HStack(spacing: Theme.space2) {
                Image(systemName: symbol).font(Theme.textTitle).frame(width: 18).foregroundStyle(isSelected ? Theme.accent : Theme.muted)
                Text(title).font(isSelected ? Theme.textHeading : Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let count, count > 0 {
                    Text("\(count)").font(Theme.textLabel).foregroundStyle(Theme.muted).monospacedDigit()
                }
            }
            .padding(.horizontal, Theme.space3)
            .frame(height: Theme.toolButton)
            .background(RoundedRectangle(cornerRadius: Theme.radius)
                .fill(isSelected || targeted ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(targeted ? Theme.accent : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(count.map { $0 == 1 ? "1 document" : "\($0) documents" } ?? "")
        if let drop {
            row.dropDestination(for: StartDropItem.self) { drops, _ in drop(drops) } isTargeted: { targeted = $0 }
        } else {
            row
        }
    }
}
