import SwiftUI

/// Home keeps the main actions on the quiet edge of the painting.
struct StartBanner: View {
    let width: CGFloat
    static let artwork = Bundle.module.url(forResource: "StartArtwork", withExtension: "jpg")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space5) {
            Text("Welcome to Chroma")
                .font(width < 800 ? Theme.textLargeTitle : Theme.textDisplay)
                .foregroundStyle(Theme.onArtwork)
                .accessibilityAddTraits(.isHeader)
            StartActions(onArtwork: true)
        }
        .padding(.leading, width < 800 ? Theme.space5 : Theme.space6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: min(300, max(144, width * 0.22)))
        .background {
            Theme.artworkShade
            if let artwork = Self.artwork {
                Image(nsImage: artwork).resizable().scaledToFill().accessibilityHidden(true)
            }
            LinearGradient(stops: [
                .init(color: Theme.artworkShade.opacity(0.42), location: 0),
                .init(color: Theme.artworkShade.opacity(0.32), location: 0.32),
                .init(color: .clear, location: 0.60)
            ], startPoint: .leading, endPoint: .trailing)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.space4))
    }
}

struct StartActions: View {
    @Environment(AppModel.self) private var app
    var onArtwork = false

    var body: some View {
        let layout = onArtwork ? AnyLayout(HStackLayout(spacing: Theme.space3)) : AnyLayout(VStackLayout(spacing: Theme.space2))
        layout {
            Button { app.presentNewDocument(from: nil) } label: {
                label("New Document…", symbol: "plus")
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(ChromaButtonStyle(.primary))
            .help("New Document (⌘N)")
            Button { DocumentActions.showOpenPanel(app) } label: {
                label("Open…", symbol: "folder")
            }
            .buttonStyle(ChromaButtonStyle(.secondary))
            .help("Open files (⌘O)")
        }
    }

    private func label(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(Theme.textHeading)
            .frame(maxWidth: onArtwork ? nil : .infinity, minHeight: Theme.toolButton, alignment: .leading)
            .padding(.horizontal, onArtwork ? Theme.space1 : 0)
    }
}

struct StartSearch: View {
    let title: String
    @Binding var query: String
    var width: CGFloat = 216
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.space2) {
            Button { focused = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain)
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel(title)
                .help("\(title) (⌘F)")
            TextField(title, text: $query)
                .textFieldStyle(.plain).font(Theme.textBody).foregroundStyle(Theme.fg)
                .accessibilityLabel(title)
                .focused($focused)
                .onExitCommand {
                    if query.isEmpty { focused = false } else { query = "" }
                }
            if !query.isEmpty {
                Button { query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(ChromaIconButtonStyle())
                    .accessibilityLabel("Clear search").help("Clear search")
            }
        }
        .foregroundStyle(Theme.muted)
        .padding(.leading, Theme.space3).padding(.trailing, Theme.space1)
        .frame(width: width, height: 32)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius)
            .strokeBorder(focused ? Theme.accent : Theme.lineStrong, lineWidth: focused ? 2 : 1))
    }
}

struct StartNoResults: View {
    @Binding var query: String

    var body: some View {
        VStack(spacing: Theme.space3) {
            Text("No matches for “\(query)”").font(Theme.textTitle).lineLimit(2)
            Button("Clear search") { query = "" }.buttonStyle(ChromaButtonStyle())
        }
        .padding(Theme.space5)
        .frame(maxWidth: .infinity, minHeight: 160)
    }
}
