import AppKit
import SwiftUI

/// Filtering and sorting are local to Start. The Dock and File menu keep opening order.
enum RecentOrder: String, CaseIterable {
    case opened = "Last opened"
    case name = "Name"
    case kind = "File type"

    func results(_ urls: [URL], matching query: String) -> [URL] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? urls : urls.filter { $0.path.localizedStandardContains(term) }
        guard self != .opened else { return matches }
        return matches.sorted { a, b in
            if self == .kind {
                let type = a.pathExtension.localizedStandardCompare(b.pathExtension)
                if type != .orderedSame { return type == .orderedAscending }
            }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }
}

struct StartRecents: View {
    let recents: RecentDocuments
    let home: Bool
    let width: CGFloat
    let browse: () -> Void
    let choose: (StartTemplate) -> Void
    let newProject: (URL) -> Void
    @Environment(AppModel.self) private var app
    @AppStorage("chroma.start.recentsLayout") private var layout = RecentsLayout.grid.rawValue
    @State private var order = RecentOrder.opened
    @State private var query = ""
    @Binding var clearedRecents: [URL]?

    var body: some View {
        let files = order.results(recents.urls, matching: query)
        ScrollView {
            VStack(alignment: .leading, spacing: width < 800 ? Theme.space4 : Theme.space5) {
                if home {
                    StartBanner(width: width)
                    QuickStart(width: width, browse: browse, choose: choose)
                }
                VStack(alignment: .leading, spacing: Theme.space4) {
                    header(count: files.count)
                    if recents.urls.isEmpty {
                        empty
                    } else if files.isEmpty {
                        StartNoResults(query: $query)
                    } else if layout == RecentsLayout.list.rawValue {
                        LazyVStack(spacing: Theme.space1) { items(files, grid: false) }
                    } else {
                        LazyVGrid(columns: StartGallery.columns, spacing: Theme.space4) { items(files, grid: true) }
                    }
                }
            }
            .padding(.bottom, Theme.space4)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func header(count: Int) -> some View {
        HStack(spacing: Theme.space2) {
            Text("Recent").font(Theme.textLargeTitle).accessibilityAddTraits(.isHeader)
            if !recents.urls.isEmpty {
                Text("\(count)").font(Theme.textBody).foregroundStyle(Theme.muted).monospacedDigit()
            }
            Spacer()
            if !recents.urls.isEmpty {
                StartSearch(title: "Search recent files", query: $query)
                Menu {
                    Picker("Sort by", selection: $order) {
                        ForEach(RecentOrder.allCases, id: \.self) { Text($0.rawValue) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down").accessibilityLabel("Sort by")
                }
                .menuStyle(.button)
                .buttonStyle(ChromaIconButtonStyle(size: 32))
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityValue(order.rawValue)
                .help("Sort by \(order.rawValue.lowercased())")
                LayoutToggle()
                Menu {
                    Button("Clear All Recent Files", action: clearRecents)
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Recent file actions")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(ChromaIconButtonStyle(size: 32))
                .fixedSize()
                .help("Recent file actions")
            }
            if clearedRecents != nil {
                Button(action: undoClearRecents) { Label("Undo Clear", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(ChromaButtonStyle())
                    .help("Put the cleared files back in Recent")
            }
        }
        .frame(minHeight: 32)
    }

    private func items(_ files: [URL], grid: Bool) -> some View {
        ForEach(files, id: \.self) { url in
            RecentItem(url: url, grid: grid, open: { DocumentActions.open(url, app: app) },
                       remove: { remove(url) }, newProject: { newProject(url) })
        }
    }

    private var empty: some View {
        Button { DocumentActions.showOpenPanel(app) } label: {
            VStack(spacing: Theme.space2) {
                Image(systemName: "photo.on.rectangle.angled").font(Theme.textDisplay).foregroundStyle(Theme.muted)
                Text("Drop files here or click to open").font(Theme.textTitle)
                Text("Files you open will appear in Recent.").font(Theme.textBody).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, minHeight: home ? 168 : 260)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusBox))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusBox)
                .strokeBorder(Theme.lineStrong, style: StrokeStyle(lineWidth: 1, dash: [6, 5])))
            .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle())
        .accessibilityLabel("Open files")
    }

    private func clearRecents() {
        let cleared = recents.urls
        guard !cleared.isEmpty else { return }
        withAnimation(Theme.ease(Theme.dur2)) {
            query = ""
            recents.clear()
            clearedRecents = cleared
        }
    }

    private func undoClearRecents() {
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

private struct RecentItem: View {
    let url: URL
    let grid: Bool
    let open: () -> Void
    let remove: () -> Void
    let newProject: () -> Void
    @State private var modified: Date?
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: grid ? .topTrailing : .trailing) {
            Button(action: open) {
                StartFileLabel(url: url, grid: grid, missing: false, hovering: hovering, modified: modified)
            }
            .buttonStyle(TileButtonStyle())
            .help(url.path)
            .accessibilityLabel("Open \(url.lastPathComponent)")
            .accessibilityAction(named: "Remove from Recents", remove)
            ItemActionsButton(name: url.lastPathComponent, visible: hovering) { actions }
                .padding(Theme.space2)
        }
        .onHover { hovering = $0 }
        .contextMenu { actions }
        .draggable(StartDragItem.recent(url).payload) {
            Label(url.lastPathComponent, systemImage: "photo").padding(Theme.space2)
        }
        .task(id: url) {
            let date = await Task.detached(priority: .utility) { [url] in
                try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.value
            if !Task.isCancelled { modified = date }
        }
    }

    @ViewBuilder private var actions: some View {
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
