// Start window ▸ a project: breadcrumbs, its folders and documents (grid or list), and the ways to organize
// them — New Folder, Add Files…, drag and drop (from Finder, from Recent, between folders and breadcrumbs, onto
// projects in the sidebar), and the same actions in context and ⋯ menus for the keyboard.
import ChromaIO
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// What a Start window drop target accepts: documents from Finder, or items dragged within the window.
nonisolated enum StartDropItem: Transferable, Sendable {
    case document(URL)
    case item(StartDragItem)

    struct NotADocument: Error {}

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (url: URL) throws -> StartDropItem in
            guard url.isFileURL else { throw NotADocument() }
            return .document(url)
        })
        ProxyRepresentation(importing: { (text: String) throws -> StartDropItem in
            guard let item = StartDragItem(payload: text) else { throw NotADocument() }
            return .item(item)
        })
    }
}

extension ProjectLibrary {
    /// Applies a drop of `StartDropItem`s at a place.
    @discardableResult
    func accept(_ drops: [StartDropItem], at loc: ProjectLocation) -> Bool {
        var items: [StartDragItem] = [], urls: [URL] = []
        for d in drops {
            switch d {
            case .document(let u): urls.append(u)
            case .item(let i): items.append(i)
            }
        }
        return withAnimation(Theme.ease(Theme.dur2)) { accept(items, urls: urls, at: loc) }
    }
}

/// The grid/list switch shared by Recent and projects (one stored preference).
struct LayoutToggle: View {
    @AppStorage("chroma.start.recentsLayout") private var layoutRaw = RecentsLayout.grid.rawValue
    private var layout: RecentsLayout { RecentsLayout(rawValue: layoutRaw) ?? .grid }

    var body: some View {
        HStack(spacing: 2) {
            button(.grid, symbol: "square.grid.2x2", name: "Show as grid")
            button(.list, symbol: "list.bullet", name: "Show as list")
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Layout")
    }

    private func button(_ l: RecentsLayout, symbol: String, name: String) -> some View {
        Button { layoutRaw = l.rawValue } label: { Image(systemName: symbol) }
            .buttonStyle(ChromaIconButtonStyle(isSelected: layout == l, size: Theme.hitMin))
            .help(name)
            .accessibilityLabel(name)
            .accessibilityAddTraits(layout == l ? .isSelected : [])
    }
}

/// One project's contents on the Start window.
struct ProjectPane: View {
    let projectID: UUID
    let inset: CGFloat
    @Environment(AppModel.self) private var app
    @AppStorage("chroma.start.recentsLayout") private var layoutRaw = RecentsLayout.grid.rawValue
    @State private var folderID: UUID?
    @State private var renamingFolder: UUID?
    @State private var renameText = ""
    @State private var pendingDelete: ProjectFolder?
    @State private var dropTargeted = false
    private let library = ProjectLibrary.shared

    private var layout: RecentsLayout { RecentsLayout(rawValue: layoutRaw) ?? .grid }
    private var here: ProjectLocation { ProjectLocation(projectID: projectID, folderID: folderID) }

    var body: some View {
        let folders = library.subfolders(of: here)
        let files = library.files(in: here)
        VStack(alignment: .leading, spacing: Theme.space3) {
            header(count: folders.count + files.count)
            if folders.isEmpty && files.isEmpty {
                emptyState
            } else {
                ScrollView {
                    switch layout {
                    case .grid:
                        LazyVGrid(columns: StartGallery.columns, spacing: Theme.space4) {
                            ForEach(folders) { f in folderItem(f, grid: true) }
                            ForEach(files) { f in fileItem(f, grid: true) }
                        }
                        .padding(.bottom, Theme.space3)
                    case .list:
                        LazyVStack(spacing: 2) {
                            ForEach(folders) { f in folderItem(f, grid: false) }
                            ForEach(files) { f in fileItem(f, grid: false) }
                        }
                        .padding(.bottom, Theme.space3)
                    }
                }
            }
        }
        .padding(.horizontal, inset).padding(.vertical, Theme.space5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusBox)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .padding(Theme.space1)
                .opacity(dropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        )
        .dropDestination(for: StartDropItem.self) { drops, _ in
            library.accept(drops, at: here)
        } isTargeted: { dropTargeted = $0 }
        .task(id: projectID) { await library.refresh(project: projectID) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refresh(project: projectID) }
        }
        .onChange(of: library.folders) { _, _ in
            // The folder being shown was deleted or moved to another project: go up to what still exists.
            if let id = folderID, library.folder(id)?.projectID != projectID { folderID = nil }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Folder", role: .destructive) {
                if let f = pendingDelete { withAnimation(Theme.ease(Theme.dur2)) { library.deleteFolder(f.id) } }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Its folders and document links go too. The documents stay on disk.")
        }
    }

    private var deleteTitle: String {
        guard let f = pendingDelete else { return "" }
        return "Delete “\(f.name)” and everything in it?"
    }

    // MARK: Header

    private func header(count: Int) -> some View {
        HStack(spacing: Theme.space2) {
            breadcrumbs
            if count > 0 {
                Text(count == 1 ? "1 item" : "\(count) items").font(Theme.textLabel).foregroundStyle(Theme.muted).monospacedDigit()
            }
            Spacer(minLength: Theme.space2)
            Button { newFolder() } label: { Image(systemName: "folder.badge.plus") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("New Folder")
                .accessibilityLabel("New Folder")
            Button { addFiles() } label: { Image(systemName: "plus") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("Add documents to this \(folderID == nil ? "project" : "folder")")
                .accessibilityLabel("Add Files")
            LayoutToggle()
        }
        .frame(minHeight: Theme.hitMin)
    }

    private var breadcrumbs: some View {
        let chain = library.ancestry(of: folderID)
        return HStack(spacing: Theme.space1) {
            Crumb(title: library.project(projectID)?.name ?? "Project", symbol: "rectangle.stack", isCurrent: chain.isEmpty,
                  location: ProjectLocation(projectID: projectID, folderID: nil)) { folderID = nil }
            ForEach(chain) { f in
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                Crumb(title: f.name, symbol: nil, isCurrent: f.id == folderID,
                      location: ProjectLocation(projectID: projectID, folderID: f.id)) { folderID = f.id }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path")
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: Theme.space3) {
            Image(systemName: folderID == nil ? "rectangle.stack" : "folder")
                .font(.system(size: 28, weight: .light)).foregroundStyle(Theme.muted)
            Text(folderID == nil ? "This project is empty" : "This folder is empty")
                .font(Theme.textHeading).foregroundStyle(Theme.fg)
            HStack(spacing: Theme.space2) {
                Button("Add Files…") { addFiles() }.buttonStyle(ChromaButtonStyle(.secondary))
                Button("New Folder") { newFolder() }.buttonStyle(ChromaButtonStyle(.ghost))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Items

    private func folderItem(_ f: ProjectFolder, grid: Bool) -> some View {
        let count = library.itemCount(in: ProjectLocation(projectID: projectID, folderID: f.id))
        return FolderItem(folder: f, count: count, grid: grid, open: { folderID = f.id }) {
            Button("Open") { folderID = f.id }
            Button("Rename…") { renameText = f.name; renamingFolder = f.id }
            MoveToMenu(projectID: projectID, moving: .folder(f.id), current: ProjectLocation(projectID: projectID, folderID: f.parentID))
            Divider()
            Button("Delete Folder…", role: .destructive) { requestDelete(f) }
        }
        .popover(isPresented: Binding(get: { renamingFolder == f.id }, set: { if !$0 { renamingFolder = nil } }), arrowEdge: .bottom) {
            NamePrompt(title: "Rename Folder", fieldLabel: "Folder name", text: $renameText, actionTitle: "Rename",
                       note: nil, onCancel: { renamingFolder = nil }) {
                library.renameFolder(f.id, to: renameText)
                renamingFolder = nil
            }
        }
    }

    private func fileItem(_ f: ProjectFile, grid: Bool) -> some View {
        let missing = library.missing.contains(f.id)
        return ProjectFileItem(file: f, isMissing: missing, grid: grid, open: { open(f) }) {
            Button(missing ? "Locate…" : "Open") { missing ? locate(f) : open(f) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
                .disabledMenuItem(because: missing ? "Chroma can't find this document." : nil)
            MoveToMenu(projectID: projectID, moving: .file(f.id), current: ProjectLocation(projectID: projectID, folderID: f.folderID))
            Divider()
            Button("Remove from Project") { withAnimation(Theme.ease(Theme.dur2)) { library.removeFile(f.id) } }
        }
    }

    // MARK: Actions

    private func newFolder() {
        guard let f = library.createFolder(in: here) else { return }
        renameText = f.name
        renamingFolder = f.id
    }

    private func requestDelete(_ f: ProjectFolder) {
        if library.itemCount(in: ProjectLocation(projectID: projectID, folderID: f.id)) == 0 {
            withAnimation(Theme.ease(Theme.dur2)) { library.deleteFolder(f.id) }
        } else {
            pendingDelete = f
        }
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentIO.readableTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Add"
        panel.message = "Choose documents to add to “\(library.ancestry(of: folderID).last?.name ?? library.project(projectID)?.name ?? "this project")”. They stay where they are on disk."
        guard panel.runModal() == .OK else { return }
        library.add(panel.urls, to: here)
    }

    private func open(_ f: ProjectFile) {
        guard let url = library.resolve(f.id) else {
            askAboutMissing(f)
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        DocumentActions.open(url, app: app)
    }

    private func askAboutMissing(_ f: ProjectFile) {
        let alert = NSAlert()
        alert.messageText = "Chroma can't find “\(f.url.lastPathComponent)”."
        alert.informativeText = "It was last at \(f.url.deletingLastPathComponent().path). It may have been deleted or moved to a drive that isn't connected."
        alert.addButton(withTitle: "Locate…")
        alert.addButton(withTitle: "Remove from Project")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: locate(f)
        case .alertSecondButtonReturn: library.removeFile(f.id)
        default: break
        }
    }

    private func locate(_ f: ProjectFile) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentIO.readableTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Find “\(f.url.lastPathComponent)”."
        panel.nameFieldStringValue = f.url.lastPathComponent
        let dir = f.url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dir.path) { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        library.relocate(f.id, to: url)
    }
}

// MARK: - Pieces

/// A breadcrumb: navigates on click and takes drops (move or add here).
private struct Crumb: View {
    let title: String
    let symbol: String?
    let isCurrent: Bool
    let location: ProjectLocation
    let action: () -> Void
    @State private var targeted = false
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.space1) {
                if let symbol { Image(systemName: symbol).foregroundStyle(Theme.muted) }
                Text(title)
                    .font(isCurrent ? Theme.textLargeTitle : Theme.textHeading)
                    .foregroundStyle(isCurrent ? Theme.fg : Theme.muted)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, Theme.space1)
            .frame(minHeight: Theme.hitMin)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .fill(targeted ? Theme.selectedTint : (hovering && !isCurrent ? Theme.hoverTint : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isCurrent ? [.isHeader, .isSelected] : [])
        .help(isCurrent ? title : "Go to \(title)")
        .dropDestination(for: StartDropItem.self) { drops, _ in
            ProjectLibrary.shared.accept(drops, at: location)
        } isTargeted: { targeted = $0 }
    }
}

/// Move To ▸ for a folder or document: any folder in this project, or another project's top level.
struct MoveToMenu: View {
    let projectID: UUID
    let moving: StartDragItem
    let current: ProjectLocation
    private let library = ProjectLibrary.shared

    var body: some View {
        Menu("Move To") {
            let projectName = library.project(projectID)?.name ?? "Project"
            button(projectName, to: ProjectLocation(projectID: projectID, folderID: nil))
            ForEach(library.folderTree(project: projectID), id: \.folder.id) { entry in
                button(String(repeating: "    ", count: entry.depth + 1) + entry.folder.name,
                       to: ProjectLocation(projectID: projectID, folderID: entry.folder.id))
            }
            let others = library.sortedProjects.filter { $0.id != projectID }
            if !others.isEmpty {
                Divider()
                Section("Other Projects") {
                    ForEach(others) { p in button(p.name, to: ProjectLocation(projectID: p.id, folderID: nil)) }
                }
            }
        }
    }

    private func button(_ title: String, to loc: ProjectLocation) -> some View {
        let reason: String? = if loc == current {
            "It's already here."
        } else if case .folder(let id) = moving, loc.projectID == projectID, let target = loc.folderID,
                  library.isFolder(target, inside: id) {
            "A folder can't go inside itself."
        } else { nil }
        return Button(title) {
            withAnimation(Theme.ease(Theme.dur2)) { _ = library.accept([moving], at: loc) }
        }
        .disabledMenuItem(because: reason)
    }
}

/// The ⋯ button on a tile or row: the same actions as its context menu, reachable with Tab. Visible on hover
/// or when it has keyboard focus.
struct ItemActionsButton<Actions: View>: View {
    let name: String
    let visible: Bool
    @ViewBuilder let actions: () -> Actions
    @FocusState private var focused: Bool

    var body: some View {
        Menu { actions().keepsHelpInMenuWithHelp() } label: { Image(systemName: "ellipsis").accessibilityLabel("Actions for \(name)") }
            .menuStyle(.button)
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .menuIndicator(.hidden)
            .fixedSize()
            .background(Circle().fill(Theme.surface).opacity(0.9))
            .focused($focused)
            .opacity(visible || focused ? 1 : 0)
            .help("Actions for \(name)")
            .accessibilityLabel("Actions for \(name)")
    }
}

private struct FolderItem<Actions: View>: View {
    let folder: ProjectFolder
    let count: Int
    let grid: Bool
    let open: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var hovering = false
    @State private var targeted = false

    var body: some View {
        let tint = targeted ? Theme.selectedTint : (hovering ? Theme.hoverTint : Color.clear)
        let countText = count == 1 ? "1 item" : "\(count) items"
        ZStack(alignment: grid ? .topTrailing : .trailing) {
            Button(action: open) {
                if grid {
                    VStack(alignment: .leading, spacing: Theme.space2) {
                        ZStack {
                            RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.surface)
                            Image(systemName: "folder.fill").font(Theme.textDisplay).foregroundStyle(Theme.accent)
                        }
                        .frame(height: StartGallery.height)
                        Text(folder.name).font(Theme.textHeading).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                        Text(countText).font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                    .padding(Theme.space2)
                    .background(RoundedRectangle(cornerRadius: Theme.radius).fill(tint))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(targeted ? Theme.accent : .clear, lineWidth: 1.5))
                    .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
                } else {
                    HStack(spacing: Theme.space3) {
                        ZStack {
                            RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                            Image(systemName: "folder.fill").font(.system(size: 14)).foregroundStyle(Theme.muted)
                        }
                        .frame(width: 44, height: 32)
                        Text(folder.name).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Theme.space2)
                        Text(countText).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(width: 96, alignment: .trailing)
                            .padding(.trailing, 22 + Theme.space3)
                    }
                    .padding(.horizontal, Theme.space2)
                    .frame(height: 44)
                    .background(RoundedRectangle(cornerRadius: Theme.radius).fill(tint))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(targeted ? Theme.accent : .clear, lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(TileButtonStyle())
            .help("Open folder “\(folder.name)”")
            .accessibilityLabel("Folder \(folder.name), \(countText)")

            ItemActionsButton(name: folder.name, visible: hovering, actions: actions)
                .padding(grid ? Theme.space2 + 2 : Theme.space2)
        }
        .onHover { hovering = $0 }
        .contextMenu { actions() }
        .draggable(StartDragItem.folder(folder.id).payload) {
            Label(folder.name, systemImage: "folder.fill").padding(Theme.space2)
        }
        .dropDestination(for: StartDropItem.self) { drops, _ in
            ProjectLibrary.shared.accept(drops, at: ProjectLocation(projectID: folder.projectID, folderID: folder.id))
        } isTargeted: { targeted = $0 }
    }
}

private struct ProjectFileItem<Actions: View>: View {
    let file: ProjectFile
    let isMissing: Bool
    let grid: Bool
    let open: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: grid ? .topTrailing : .trailing) {
            Button(action: open) {
                StartFileLabel(url: file.url, grid: grid, missing: isMissing, hovering: hovering)
            }
            .buttonStyle(TileButtonStyle())
            .help(isMissing ? "Can't find \(file.url.path). Click to locate it." : file.url.path)
            .accessibilityLabel(isMissing ? "\(file.url.lastPathComponent), missing" : "Open \(file.url.lastPathComponent)")

            ItemActionsButton(name: file.url.lastPathComponent, visible: hovering, actions: actions)
                .padding(grid ? Theme.space2 + 2 : Theme.space2)
        }
        .onHover { hovering = $0 }
        .contextMenu { actions() }
        .draggable(StartDragItem.file(file.id).payload) {
            Label(file.url.lastPathComponent, systemImage: "photo").padding(Theme.space2)
        }
    }
}

enum StartGallery {
    static let height: CGFloat = 148
    static let columns = [GridItem(.adaptive(minimum: 192), spacing: Theme.space4)]
}

/// Recent and project files use identical preview sizes and file labels.
struct StartFileLabel: View {
    let url: URL
    let grid: Bool
    let missing: Bool
    let hovering: Bool
    var modified: Date?

    var body: some View {
        Group {
            if grid {
                VStack(alignment: .leading, spacing: Theme.space2) {
                    FileThumbnail(url: url, isMissing: missing, size: CGSize(width: 264, height: StartGallery.height))
                        .frame(height: StartGallery.height)
                    name
                    HStack(spacing: Theme.space2) {
                        status
                        if let modified {
                            Text("·").accessibilityHidden(true)
                            Text(modified.formatted(.relative(presentation: .named)))
                        }
                    }
                    .font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1)
                }
                .padding(Theme.space2)
            } else {
                HStack(spacing: Theme.space3) {
                    FileThumbnail(url: url, isMissing: missing, size: CGSize(width: 56, height: 40), symbolSize: 12)
                        .frame(width: 56, height: 40)
                    VStack(alignment: .leading, spacing: Theme.space1) {
                        name
                        Text((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                            .font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: Theme.space2)
                    status.frame(width: 96, alignment: .leading)
                    if let modified {
                        Text(modified.formatted(.relative(presentation: .named)))
                            .font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(width: 120, alignment: .trailing)
                    }
                }
                .padding(.trailing, Theme.space6)
                .padding(.horizontal, Theme.space2)
                .frame(height: 56)
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.radiusBox).fill(hovering ? Theme.hoverTint : .clear))
        .contentShape(RoundedRectangle(cornerRadius: Theme.radiusBox))
    }

    private var name: some View {
        Text(url.deletingPathExtension().lastPathComponent)
            .font(Theme.textHeading).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder private var status: some View {
        if missing {
            Label("Missing", systemImage: "exclamationmark.triangle.fill")
                .font(Theme.textLabel).foregroundStyle(Theme.danger)
        } else {
            Text(url.pathExtension.uppercased()).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1)
        }
    }
}

/// A Quick Look thumbnail in a stage-colored box, or a placeholder symbol (a warning for missing documents).
struct FileThumbnail: View {
    let url: URL
    var isMissing = false
    let size: CGSize
    var symbolSize: CGFloat = 22
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage)
            if isMissing {
                Image(systemName: "questionmark.folder").font(.system(size: symbolSize)).foregroundStyle(Theme.muted)
            } else if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).padding(size.height > 40 ? Theme.space1 : 2)
            } else {
                Image(systemName: "photo").font(.system(size: symbolSize)).foregroundStyle(Theme.muted)
            }
        }
        .task(id: isMissing ? nil : url) {
            guard !isMissing else { image = nil; return }
            // Background work at utility QoS keeps Quick Look's decode on the efficiency cores.
            let scale = scale, size = size, url = url
            let work = Task.detached(priority: .utility) {
                await RecentDocuments.thumbnail(for: url, size: size, scale: scale)
            }
            image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
    }
}
