import ChromaCore
import SwiftUI

/// Panel of tileable patterns (built-in procedural presets + user-defined patterns).
/// Click selects a pattern; Fill tiles it onto the selection or active pixel layer; + defines a new pattern.
public struct PatternsPanel: View {
    @Environment(EditorSession.self) private var session
    private let store = PatternPresetStore.shared

    @State private var renamingPattern: ChromaCore.Pattern?
    @State private var renameText = ""

    public init() {}

    public var body: some View {
        let selected = store.selectedPattern
        let fillReason = session.inkReason(.patternFill) ?? session.availability.exactPixelEdit
        let fillProblem = fillReason ?? (selected == nil ? "Select a pattern first." : nil)
        let defineProblem = session.inkReason(.pattern) ?? session.availability.needsLayer
        // Pattern samples are raw numbers: show them as this document would paint them.
        let colors = session.layerRows.document.profile.interface.stored

        VStack(spacing: 0) {
            ScrollView {
                if store.patterns.isEmpty {
                    EmptyNote(text: "No patterns. Use + or Edit ▸ Define Pattern… to save one.")
                        .padding(Theme.space3)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 48, maximum: 68), spacing: Theme.space2)],
                        alignment: .leading,
                        spacing: Theme.space2
                    ) {
                        ForEach(store.patterns) { pattern in
                            PatternPresetTile(
                                pattern: pattern,
                                thumbnail: store.thumbnail(for: pattern, colors: colors),
                                isSelected: selected?.id == pattern.id,
                                canFill: fillReason == nil,
                                onSelect: { store.selectedPatternID = pattern.id },
                                onFill: {
                                    store.selectedPatternID = pattern.id
                                    session.fillSelection(with: pattern)
                                },
                                onRename: { beginRename(pattern) },
                                onDelete: { store.delete(id: pattern.id) }
                            )
                        }
                    }
                    .padding(Theme.space2)
                }
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer(selected: selected, fillProblem: fillProblem, defineProblem: defineProblem)
        }
        .background(Theme.surface)
        .popover(item: $renamingPattern, arrowEdge: .bottom) { pattern in
            PresetNamePopover(
                title: "Rename Pattern",
                actionTitle: "Rename",
                name: $renameText,
                onConfirm: {
                    store.rename(id: pattern.id, to: renameText)
                    renamingPattern = nil
                },
                onCancel: { renamingPattern = nil }
            )
        }
    }

    private func footer(selected: ChromaCore.Pattern?, fillProblem: String?, defineProblem: String?) -> some View {
        HStack(spacing: Theme.space1) {
            if let selected {
                Text("\(selected.name) · \(selected.width)×\(selected.height)")
                    .font(Theme.textLabel)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("No pattern selected")
                    .font(Theme.textLabel)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.space1)

            Button("Fill") {
                if let selected { session.fillSelection(with: selected) }
            }
            .buttonStyle(OptionButtonStyle())
            .disabled(because: fillProblem)
            .help(fillProblem ?? "Fill the selection or active layer with “\(selected?.name ?? "Pattern")”")

            Button {
                session.promptDefinePattern(into: store)
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .disabled(because: defineProblem)
            .help(defineProblem ?? "Define a pattern from the selection or active layer")
            .accessibilityLabel("Define pattern")

            Button {
                if let selected { store.delete(id: selected.id) }
            } label: {
                Image(systemName: "trash").font(.system(size: 11))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .disabled(because: selected == nil ? "Select a pattern to delete." : nil)
            .accessibilityLabel("Delete selected pattern")

            Menu {
                if let selected {
                    Button("Fill with “\(selected.name)”") { session.fillSelection(with: selected) }
                        .disabled(fillProblem != nil)
                    Button("Rename “\(selected.name)”…") { beginRename(selected) }
                    Button("Delete “\(selected.name)”", role: .destructive) { store.delete(id: selected.id) }
                    Divider()
                }
                Button("Define Pattern…") { session.promptDefinePattern(into: store) }
                    .disabled(defineProblem != nil)
                Button("Restore Default Patterns") { store.restoreDefaults() }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.fg)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help("Pattern actions")
            .accessibilityLabel("Pattern actions")
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(Theme.bg)
    }

    private func beginRename(_ pattern: ChromaCore.Pattern) {
        renameText = pattern.name
        renamingPattern = pattern
    }
}

private struct PatternPresetTile: View {
    let pattern: ChromaCore.Pattern
    let thumbnail: CGImage?
    let isSelected: Bool
    let canFill: Bool
    let onSelect: () -> Void
    let onFill: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            ZStack {
                Checkerboard(cell: 5)
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fill)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(isSelected ? Theme.accent : (hovering ? Theme.muted : Theme.lineStrong),
                                  lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .help("\(pattern.name) (\(pattern.width) × \(pattern.height) px)")
        .accessibilityLabel("\(pattern.name), \(pattern.width) by \(pattern.height) pixels")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Fill Selection / Layer", action: onFill).disabled(!canFill)
            Divider()
            Button("Rename…", action: onRename)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
