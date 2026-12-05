// Shown when no document is open: New, Open, recent files (grid or list; each recent can be removed, or all
// cleared) and projects (StartProjects.swift; a recent can be added to one by menu or drag).
import AppKit
import ChromaIO
import SwiftUI

/// How the start window lays out recent files.
enum RecentsLayout: String { case grid, list }

/// What the Start window's right side shows.
enum StartSelection: Hashable {
    case recent
    case project(UUID)

    init(stored: String) {
        if let id = UUID(uuidString: stored) { self = .project(id) } else { self = .recent }
    }
    var stored: String {
        switch self {
        case .recent: "recent"
        case .project(let id): id.uuidString
        }
    }
}

struct StartView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage("chroma.start.recentsLayout") private var layoutRaw = RecentsLayout.grid.rawValue
    @AppStorage("chroma.start.selection") private var selectionRaw = "recent"
    @State private var renamingProject: UUID?
    @State private var renameText = ""
    @State private var pendingDeleteProject: Project?
    /// The list Clear just removed, while its Undo button is offered.
    @State private var clearedRecents: [URL]?
    @State private var undoExpiry: Task<Void, Never>?
    private let recents = RecentDocuments.shared
    private let library = ProjectLibrary.shared

    private var layout: RecentsLayout { RecentsLayout(rawValue: layoutRaw) ?? .grid }
    /// The stored selection, or Recent when its project is gone.
    private var selection: StartSelection {
        let s = StartSelection(stored: selectionRaw)
        if case .project(let id) = s, library.project(id) == nil { return .recent }
        return s
    }

    var body: some View {
        @Bindable var host = app.startSession
        HStack(alignment: .top, spacing: 0) {
            sidebar
                .padding(Theme.space5)
                .frame(width: StartLayout.sidebarWidth)
                .frame(maxHeight: .infinity)
                .background(Theme.surface)

            // Runs the full height, under the hidden title bar like the backgrounds beside it.
            Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea()

            Group {
                switch selection {
                case .recent: recentsPane
                case .project(let id): ProjectPane(projectID: id).id(id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // Holds the New Document sheet with room around it.
        .frame(width: NewDocumentDialog.size.width + 40, height: NewDocumentDialog.size.height + 40)
        .dropDestination(for: URL.self) { urls, _ in
            var any = false
            for u in urls where DocumentActions.openFirstPicture(u, app: app) { any = true }
            return any
        }
        .sheet(item: $host.activeDialog) { request in
            DialogHost(request: request)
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
        .onChange(of: app.sessions.count) { _, n in
            if n > 0 { dismissWindow(id: SceneID.start) }
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            StartBranding()
            VStack(alignment: .leading, spacing: Theme.space2) {
                Button { app.presentNewDocument(from: nil) } label: {
                    Label("New Document…", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ChromaButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                Button { DocumentActions.showOpenPanel(app) } label: {
                    Label("Open…", systemImage: "folder").frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ChromaButtonStyle(.secondary))
            }
            VStack(alignment: .leading, spacing: 2) {
                SidebarRow(title: "Recent", symbol: "clock", count: recents.urls.count, isSelected: selection == .recent) {
                    selectionRaw = StartSelection.recent.stored
                }
                projectsHeader
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(library.sortedProjects) { p in projectRow(p) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Library")
            if let problem = library.storageProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.textLabel).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var projectsHeader: some View {
        HStack(spacing: Theme.space2) {
            Text("Projects").font(Theme.textLabel).foregroundStyle(Theme.muted).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { newProject() } label: { Image(systemName: "plus") }
                .buttonStyle(ChromaIconButtonStyle(size: 24))
                .help("New Project")
                .accessibilityLabel("New Project")
        }
        .padding(.leading, Theme.space2)
        .padding(.top, Theme.space3)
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
        if selection == .project(id) { selectionRaw = StartSelection.recent.stored }
        withAnimation(Theme.ease(Theme.dur2)) { library.deleteProject(id) }
    }

    // MARK: Recent

    private var recentsPane: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            recentsHeader
            if recents.urls.isEmpty {
                RecentsEmptyState().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    switch layout {
                    case .grid:
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 168), spacing: Theme.space3)], spacing: Theme.space3) {
                            ForEach(recents.urls, id: \.self) { url in
                                RecentTile(url: url, open: { DocumentActions.open(url, app: app) }, remove: { remove(url) },
                                           newProject: { newProject(adding: [url]) })
                            }
                        }
                        .padding(.bottom, Theme.space3)
                    case .list:
                        LazyVStack(spacing: 2) {
                            ForEach(recents.urls, id: \.self) { url in
                                RecentRow(url: url, open: { DocumentActions.open(url, app: app) }, remove: { remove(url) },
                                          newProject: { newProject(adding: [url]) })
                            }
                        }
                        .padding(.bottom, Theme.space3)
                    }
                }
            }
        }
        .padding(Theme.space5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
    }

    private var recentsHeader: some View {
        HStack(spacing: Theme.space2) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
                Text("Recent").font(Theme.textLargeTitle).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
                if !recents.urls.isEmpty {
                    Text("\(recents.urls.count)").font(Theme.textBody).foregroundStyle(Theme.muted).monospacedDigit()
                }
            }
            Spacer()
            LayoutToggle()
            clearOrUndo
        }
        .frame(minHeight: Theme.hitMin)
    }

    /// Clear, swapped for Undo for a few seconds after clearing. Both stay in the layout so the slot keeps its size.
    private var clearOrUndo: some View {
        let offeringUndo = clearedRecents != nil
        return ZStack(alignment: .trailing) {
            Button("Clear") { clearRecents() }
                .buttonStyle(ChromaButtonStyle(.ghost))
                .disabled(because: recents.urls.isEmpty ? "There are no recent files." : nil)
                .help(recents.urls.isEmpty ? "There are no recent files." : "Remove every file from Recent (the files stay on disk)")
                .opacity(offeringUndo ? 0 : 1)
                .allowsHitTesting(!offeringUndo)
                .accessibilityHidden(offeringUndo)
            Button { undoClearRecents() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .help("Put the cleared files back in Recent")
                .accessibilityLabel("Undo Clear Recent")
                .opacity(offeringUndo ? 1 : 0)
                .allowsHitTesting(offeringUndo)
                .accessibilityHidden(!offeringUndo)
        }
    }

    private func clearRecents() {
        let cleared = recents.urls
        guard !cleared.isEmpty else { return }
        withAnimation(Theme.ease(Theme.dur2)) {
            recents.clear()
            clearedRecents = cleared
        }
        undoExpiry?.cancel()
        undoExpiry = Task {
            try? await Task.sleep(for: StartLayout.undoClearWindow)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.ease(Theme.dur2)) { clearedRecents = nil }
        }
    }

    private func undoClearRecents() {
        undoExpiry?.cancel()
        undoExpiry = nil
        guard let cleared = clearedRecents else { return }
        withAnimation(Theme.ease(Theme.dur2)) {
            recents.restore(cleared)
            clearedRecents = nil
        }
    }

    private func remove(_ url: URL) {
        withAnimation(Theme.ease(Theme.dur2)) { recents.remove(url) }
    }
}

/// Recent with nothing in it: a folder with a smiling face, and a short line.
private struct RecentsEmptyState: View {
    var body: some View {
        VStack(spacing: Theme.space3) {
            ZStack {
                Image(systemName: "folder").font(.system(size: 64, weight: .light))
                FolderFace().frame(width: 32, height: 16).offset(y: 8)
            }
            .foregroundStyle(Theme.muted)
            .accessibilityHidden(true)
            Text("No files here!").font(Theme.textTitle).foregroundStyle(Theme.fg)
        }
    }
}

/// Two eyes and a smile, drawn to sit inside the folder symbol's body.
private struct FolderFace: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height, eye = w * 0.16
            for x in [w * 0.18, w * 0.82] {
                ctx.fill(Path(ellipseIn: CGRect(x: x - eye / 2, y: 0, width: eye, height: eye * 1.25)), with: .foreground)
            }
            var smile = Path()
            smile.move(to: CGPoint(x: w * 0.25, y: h * 0.62))
            smile.addQuadCurve(to: CGPoint(x: w * 0.75, y: h * 0.62), control: CGPoint(x: w * 0.5, y: h * 1.15))
            ctx.stroke(smile, with: .foreground, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
    }
}

/// Start window measurements shared by the sidebar and its branding.
private enum StartLayout {
    static let sidebarWidth: CGFloat = 232
    /// The height of the app icon and name at the top of the sidebar.
    static let brandingHeight: CGFloat = 45.25
    /// How long Undo stays offered after Clear.
    static let undoClearWindow: Duration = .seconds(8)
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
                .frame(width: StartLayout.brandingHeight, height: StartLayout.brandingHeight)
            Text("Chroma").font(Theme.textLargeTitle).foregroundStyle(Theme.fg)
        }
        .frame(height: StartLayout.brandingHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chroma")
        .accessibilityAddTraits(.isHeader)
    }
}

/// A Start window sidebar row (Recent, a project): tints when selected, optionally takes drops.
private struct SidebarRow: View {
    let title: String
    let symbol: String
    let count: Int
    let isSelected: Bool
    var drop: (([StartDropItem]) -> Bool)? = nil
    let action: () -> Void
    @State private var hovering = false
    @State private var targeted = false

    var body: some View {
        let row = Button(action: action) {
            HStack(spacing: Theme.space2) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(isSelected ? Theme.accent : Theme.muted)
                Text(title).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if count > 0 {
                    Text("\(count)").font(Theme.textLabel).foregroundStyle(Theme.muted).monospacedDigit()
                }
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.rowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.radius)
                .fill(isSelected || targeted ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(targeted ? Theme.accent : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(count == 1 ? "1 document" : "\(count) documents")
        if let drop {
            row.dropDestination(for: StartDropItem.self) { drops, _ in drop(drops) } isTargeted: { targeted = $0 }
        } else {
            row
        }
    }
}

/// Open, Show in Finder and Remove from Recents for one recent file.
private struct RecentMenu: View {
    let url: URL
    let open: () -> Void
    let remove: () -> Void
    let newProject: () -> Void
    var body: some View {
        Button("Open", action: open)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        AddToProjectMenu(url: url, newProject: newProject)
        Divider()
        Button("Remove from Recents", action: remove)
    }
}

/// Add to Project ▸ each project, or a new one.
private struct AddToProjectMenu: View {
    let url: URL
    let newProject: () -> Void
    private let library = ProjectLibrary.shared
    var body: some View {
        Menu("Add to Project") {
            ForEach(library.sortedProjects) { p in
                let loc = ProjectLocation(projectID: p.id, folderID: nil)
                let already = library.files.contains { $0.projectID == p.id && $0.path == url.standardizedFileURL.path }
                Button(p.name) { library.add([url], to: loc) }
                    .disabledMenuItem(because: already ? "It's already in this project." : nil)
            }
            if !library.projects.isEmpty { Divider() }
            Button("New Project…", action: newProject)
        }
    }
}

/// The small remove button that appears on hover.
private struct RemoveRecentButton: View {
    let url: URL
    let remove: () -> Void
    var body: some View {
        Button(action: remove) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
            .buttonStyle(ChromaIconButtonStyle(size: 20))
            .background(Circle().fill(Theme.surface))
            .overlay(Circle().strokeBorder(Theme.line, lineWidth: 1))
            .clipShape(Circle())
            .help("Remove from Recents (the file stays on disk)")
            .accessibilityLabel("Remove \(url.lastPathComponent) from Recents")
    }
}

private struct RecentTile: View {
    let url: URL
    let open: () -> Void
    let remove: () -> Void
    let newProject: () -> Void
    @State private var thumbnail: NSImage?
    @State private var hovering = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: Theme.space2) {
                    ZStack {
                        RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                        if let thumbnail {
                            Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit).padding(Theme.space1)
                        } else {
                            Image(systemName: "photo").font(.system(size: 22)).foregroundStyle(Theme.muted)
                        }
                    }
                    .frame(height: 96)
                    Text(url.deletingPathExtension().lastPathComponent)
                        .font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                    Text(url.pathExtension.uppercased())
                        .font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
                .padding(Theme.space2)
                .background(RoundedRectangle(cornerRadius: Theme.radius).fill(hovering ? Theme.hoverTint : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            }
            .buttonStyle(TileButtonStyle())
            .help(url.path)
            .accessibilityLabel("Open \(url.lastPathComponent)")
            .accessibilityAction(named: "Remove from Recents", remove)

            RemoveRecentButton(url: url, remove: remove)
                .padding(Theme.space1)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
        }
        .onHover { hovering = $0 }
        .contextMenu { RecentMenu(url: url, open: open, remove: remove, newProject: newProject) }
        .draggable(StartDragItem.recent(url).payload) {
            Label(url.lastPathComponent, systemImage: "photo").padding(Theme.space2)
        }
        .task(id: url) {
            // Previews are background work: utility QoS keeps Quick Look's decode on the efficiency cores.
            let scale = scale
            let work = Task.detached(priority: .utility) {
                await RecentDocuments.thumbnail(for: url, size: CGSize(width: 160, height: 96), scale: scale)
            }
            thumbnail = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
    }
}

private struct RecentRow: View {
    let url: URL
    let open: () -> Void
    let remove: () -> Void
    let newProject: () -> Void
    @State private var thumbnail: NSImage?
    @State private var modified: Date?
    @State private var hovering = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        HStack(spacing: Theme.space3) {
            Button(action: open) {
                HStack(spacing: Theme.space3) {
                    ZStack {
                        RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                        if let thumbnail {
                            Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit).padding(2)
                        } else {
                            Image(systemName: "photo").font(.system(size: 12)).foregroundStyle(Theme.muted)
                        }
                    }
                    .frame(width: 44, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.deletingPathExtension().lastPathComponent)
                            .font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                        Text(folder).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: Theme.space2)
                    Text(url.pathExtension.uppercased()).font(Theme.textLabel).foregroundStyle(Theme.muted)
                        .lineLimit(1).fixedSize()
                        .frame(width: 64, alignment: .leading)
                    Text(modified.map { $0.formatted(.relative(presentation: .named)) } ?? "")
                        .font(Theme.textLabel).foregroundStyle(Theme.muted)
                        .frame(width: 96, alignment: .trailing)
                }
                .padding(.horizontal, Theme.space2)
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TileButtonStyle())
            .help(url.path)
            .accessibilityLabel("Open \(url.lastPathComponent)")
            .accessibilityAction(named: "Remove from Recents", remove)

            RemoveRecentButton(url: url, remove: remove)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .padding(.trailing, Theme.space2)
        }
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(hovering ? Theme.hoverTint : Color.clear))
        .onHover { hovering = $0 }
        .contextMenu { RecentMenu(url: url, open: open, remove: remove, newProject: newProject) }
        .draggable(StartDragItem.recent(url).payload) {
            Label(url.lastPathComponent, systemImage: "photo").padding(Theme.space2)
        }
        .task(id: url) {
            let scale = scale
            let work = Task.detached(priority: .utility) { () -> (NSImage?, Date?) in
                let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let image = await RecentDocuments.thumbnail(for: url, size: CGSize(width: 44, height: 32), scale: scale)
                return (image, date)
            }
            let (image, date) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            thumbnail = image
            modified = date
        }
    }

    /// The containing folder, with the home folder shown as ~.
    private var folder: String {
        let dir = url.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return dir.hasPrefix(home) ? "~" + dir.dropFirst(home.count) : dir
    }
}
