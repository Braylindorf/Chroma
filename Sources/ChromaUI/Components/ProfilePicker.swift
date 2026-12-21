// The color profile picker used by New Document, Assign and Convert to Profile and Color Settings: a pop-up
// button showing the chosen profile that opens a searchable, sectioned list of every catalog profile. A profile
// that can't be used is listed greyed with its reason rather than hidden. Entries that need a file offer
// Locate Profile… (or a choice among the matching files); the resolver checks the file and Color Settings
// remembers it.
import AppKit
import ChromaCore
import PrismColorCatalog
import PrismColorCore
import SwiftUI
import UniformTypeIdentifiers

struct ProfilePicker: View {
    /// What VoiceOver calls the control ("Color profile", "Destination profile").
    let label: String
    let library: ProfileLibrary
    let models: [ProfileColorModel]
    let action: ProfileAction
    let subject: ProfileSubject
    @Binding var selection: String?
    /// Shown when `selection` is nil: a profile that isn't in the catalog, such as a template's own.
    var customName: String? = nil
    var width: CGFloat? = nil
    /// Offers Load Profile File… for profiles outside the catalog.
    var allowsFiles = true
    /// Drawn as a field, for File ▸ New's settings column, instead of with the system bezel.
    var looksLikeField = false
    @State private var open = false
    @State private var locateProblem: String?

    var body: some View {
        let name = selection.flatMap { library.optionNow($0)?.name ?? ProfileCatalog.entry(id: $0)?.commonName } ?? customName ?? "Choose a Profile"
        let button = Button { library.load(); open.toggle() } label: { FieldMenuLabel(text: name) }
        Group {
            if looksLikeField {
                button.buttonStyle(FieldButtonStyle())
            } else {
                // The system bezel, so it sits with the native pop-up menus beside it.
                button.buttonStyle(.bordered).buttonSizing(.flexible)
            }
        }
        .frame(width: width)
        .help(name)
        .accessibilityLabel(label)
        .accessibilityValue(name)
        .accessibilityHint("Opens a searchable list of color profiles.")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ProfileListView(library: library, models: models, action: action, subject: subject, selection: selection,
                            choose: { id in selection = id; open = false },
                            locate: { row, candidate in open = false; locate(row, candidate) },
                            loadFile: allowsFiles ? { open = false; loadFile() } : nil)
        }
        .alert("Can’t use this profile file", isPresented: Binding(get: { locateProblem != nil }, set: { if !$0 { locateProblem = nil } })) {
            Button("OK") { locateProblem = nil }
        } message: { Text(locateProblem ?? "") }
        .onAppear { library.load() }
    }

    /// Asks for the file (or uses the candidate the person picked), checks it and selects the entry when it fits.
    private func locate(_ row: ProfileRow, _ candidate: URL?) {
        let id = row.id
        Task { @MainActor in
            // Let the popover close before a panel takes the window.
            await Task.yield()
            guard let url = candidate ?? Self.chooseFile(for: row) else { return }
            let result = await library.locate(id, at: url)
            guard let result else { return }
            if result.isAvailable {
                let verdict = ProfileGate.decide(result, action: action, subject: subject)
                if verdict.isAllowed { selection = id } else { locateProblem = verdict.detail }
            } else if case .unavailable(let reason, _)? = result.resolution?.availability {
                locateProblem = reason
            } else {
                locateProblem = result.buildProblem
            }
        }
    }

    /// Load Profile File…: any RGB, gray or CMYK ICC file, checked by the same gate as catalog entries.
    private func loadFile() {
        Task { @MainActor in
            await Task.yield()
            let panel = NSOpenPanel()
            panel.title = "Load Profile File"
            panel.prompt = "Load"
            panel.allowedContentTypes = ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                let option = try await library.load(file: url)
                guard models.contains(option.model) else {
                    locateProblem = "“\(option.name)” is a \(option.model.rawValue.uppercased()) profile. Choose a \(models.map { $0.rawValue.uppercased() }.joined(separator: " or ")) profile."
                    return
                }
                let verdict = ProfileGate.decide(option, action: action, subject: subject)
                if verdict.isAllowed { selection = option.id } else { locateProblem = verdict.detail }
            } catch { locateProblem = error.localizedDescription }
        }
    }

    static func chooseFile(for row: ProfileRow) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Locate \(row.name)"
        panel.message = "Choose the ICC profile file for \(row.name)."
        panel.prompt = "Use Profile"
        panel.allowedContentTypes = ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if case .choose(let urls) = row.recovery, let first = urls.first { panel.directoryURL = first.deletingLastPathComponent() }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// The popover's list: a search field over sections of rows. Up and Down move through the rows from the search
/// field, Return chooses (or locates a file for a profile that needs one), Escape closes.
struct ProfileListView: View {
    let library: ProfileLibrary
    let models: [ProfileColorModel]
    let action: ProfileAction
    let subject: ProfileSubject
    let selection: String?
    let choose: (String) -> Void
    let locate: (ProfileRow, URL?) -> Void
    let loadFile: (() -> Void)?
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool

    static let size = CGSize(width: 380, height: 440)

    var body: some View {
        let model = ProfileListModel(options: library.options, models: models, action: action, subject: subject)
        let shown = model.filtered(query)
        let rows = shown.rows
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search profiles", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .padding(Theme.space3)
                .accessibilityLabel("Search profiles")
                .onKeyPress(.downArrow) { move(1, in: rows); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: rows); return .handled }
                .onSubmit { activate(rows.first { $0.id == highlighted } ?? (rows.count == 1 ? rows.first : nil)) }
            Rectangle().fill(Theme.line).frame(height: 1)
            if !library.isReady {
                HStack(spacing: Theme.space2) {
                    ProgressView().controlSize(.small)
                    Text("Finding the profiles on this Mac…").font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
                .padding(Theme.space3)
                .accessibilityElement(children: .combine)
            } else if rows.isEmpty {
                Text("No profile matches “\(query)”.").font(Theme.textBody).foregroundStyle(Theme.muted)
                    .padding(Theme.space4)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(shown.sections) { section in
                            Section {
                                ForEach(section.rows) { row in
                                    ProfileRowView(row: row, isSelected: row.id == selection, isHighlighted: row.id == highlighted,
                                                   choose: { choose(row.id) }, locate: { locate(row, $0) })
                                        .id(row.id)
                                }
                            } header: {
                                Text(section.title)
                                    .font(Theme.textLabel).fontWeight(.semibold).foregroundStyle(Theme.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, Theme.space3)
                                    .padding(.top, Theme.space2).padding(.bottom, Theme.space1)
                                    .background(Theme.surface)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                    .padding(.bottom, Theme.space2)
                }
                .onChange(of: highlighted) { _, id in if let id { proxy.scrollTo(id) } }
                .onAppear { if let selection { proxy.scrollTo(selection, anchor: .center) } }
            }
            if let loadFile {
                Rectangle().fill(Theme.line).frame(height: 1)
                HStack {
                    Button("Load Profile File…", action: loadFile)
                        .buttonStyle(ChromaButtonStyle(.ghost))
                        .help("Use an ICC profile file that isn’t in this list")
                    Spacer()
                }
                .padding(.horizontal, Theme.space2).padding(.vertical, Theme.space1)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.surface)
        .onAppear {
            highlighted = selection
            searchFocused = true
        }
    }

    private func move(_ step: Int, in rows: [ProfileRow]) {
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == highlighted }
        let next = i.map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
        highlighted = rows[next].id
    }

    private func activate(_ row: ProfileRow?) {
        guard let row else { return }
        if row.isEnabled { choose(row.id); return }
        switch row.recovery {
        case .locate: locate(row, nil)
        case .choose(let urls) where urls.count == 1: locate(row, urls[0])
        case .choose: locate(row, nil)
        case .none: break
        }
    }
}

private struct ProfileRowView: View {
    let row: ProfileRow
    let isSelected: Bool
    let isHighlighted: Bool
    let choose: () -> Void
    let locate: (URL?) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Theme.space2) {
            Button(action: choose) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
                    Image(systemName: "checkmark").font(Theme.textLabel)
                        .foregroundStyle(Theme.accent).opacity(isSelected ? 1 : 0)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: Theme.space1) {
                            Text(row.name).font(Theme.textBody)
                                .foregroundStyle(row.isEnabled ? Theme.fg : Theme.muted)
                                .lineLimit(1).truncationMode(.middle)
                            if row.isCurrent {
                                Text("Current").font(Theme.textCaption).foregroundStyle(Theme.muted)
                                    .padding(.horizontal, Theme.space1)
                                    .overlay(Capsule().strokeBorder(Theme.lineStrong, lineWidth: 1))
                            }
                        }
                        if let detail = row.verdict.short ?? row.source {
                            Text(detail).font(Theme.textLabel).foregroundStyle(Theme.muted)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!row.isEnabled)
            .accessibilityLabel(row.name)
            .accessibilityValue([isSelected ? "Selected" : nil, row.isCurrent ? "Current profile" : nil, row.verdict.short]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(row.verdict.detail ?? "")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            switch row.recovery {
            case .none: EmptyView()
            case .locate:
                Button("Locate…") { locate(nil) }
                    .buttonStyle(.link).font(Theme.textLabel)
                    .help("Choose the ICC file for \(row.name)")
                    .accessibilityLabel("Locate \(row.name)")
            case .choose(let urls):
                Menu("Choose File") {
                    ForEach(urls, id: \.self) { url in
                        Button(url.deletingLastPathComponent().lastPathComponent + " › " + url.lastPathComponent) { locate(url) }
                    }
                    Divider()
                    Button("Other…") { locate(nil) }
                }
                .menuStyle(.borderlessButton).fixedSize().font(Theme.textLabel)
                .help("Several files are named \(row.name). Choose the one to use.")
                .accessibilityLabel("Choose the file for \(row.name)")
            }
        }
        .padding(.horizontal, Theme.space3)
        .frame(minHeight: Theme.rowHeight)
        .background(Rectangle().fill(isHighlighted ? Theme.selectedTint : (hovering && row.isEnabled ? Theme.hoverTint : .clear)))
        .onHover { hovering = $0 }
        .help(row.verdict.detail ?? row.name)
    }
}
