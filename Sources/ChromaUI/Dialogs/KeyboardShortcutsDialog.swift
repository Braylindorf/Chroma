// Help ▸ Keyboard Shortcuts: a searchable list of everything in `ShortcutCatalog`.
import AppKit
import SwiftUI

struct KeyboardShortcutsDialog: View {
    @State private var query = ""
    /// Read when the dialog opens.
    @State private var all: [ShortcutEntry] = []

    var body: some View {
        let search = ShortcutQuery(query)
        let shown = all.filter(search.matches)
        let sections = shown.reduce(into: [String]()) { if !$0.contains($1.section) { $0.append($1.section) } }
        InfoDialogFrame(title: "Keyboard Shortcuts", width: 460) {
            HStack(spacing: Theme.space2) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Search shortcuts", text: $query).textFieldStyle(.plain).font(Theme.textBody)
                    .accessibilityLabel("Search shortcuts")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ChromaIconButtonStyle(size: 22)).foregroundStyle(Theme.muted)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Theme.space3)
            .frame(height: 32)
            .background(Capsule().fill(Theme.stage))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.space4) {
                    ForEach(sections, id: \.self) { s in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(s).font(Theme.textHeading).padding(.bottom, Theme.space1)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(shown.filter { $0.section == s }) { e in
                                HStack {
                                    Text(e.name).font(Theme.textBody).foregroundStyle(Theme.fg)
                                    Spacer()
                                    Text(e.keys).font(Theme.textData).foregroundStyle(Theme.muted)
                                }
                                .frame(height: Theme.rowHeight)
                                .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityAddTraits(.isStaticText)
                                .accessibilityLabel("\(e.name), \(e.spokenKeys)")
                            }
                        }
                    }
                    if shown.isEmpty, !all.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.space2) {
                            EmptyNote(text: "No shortcuts match “\(query)”.")
                            Button("Clear search") { query = "" }.buttonStyle(ChromaButtonStyle())
                        }
                    }
                }
            }
            .frame(height: 380)
        }
        .onAppear { all = ShortcutCatalog.all(in: NSApplication.shared.mainMenu) }
    }
}
