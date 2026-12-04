import ChromaCore
import SwiftUI

/// Panel of tileable patterns (built-in procedural presets + user-defined patterns).
/// Click selects a pattern. Double-click or Fill tiles it onto the paint target.
public struct PatternsPanel: View {
    @Environment(EditorSession.self) private var session
    private let store: PatternPresetStore

    @State private var renamingPattern: ChromaCore.Pattern?
    @State private var renameText = ""

    public init() { self.init(store: .shared) }

    init(store: PatternPresetStore) { self.store = store }

    public var body: some View {
        let selected = store.selectedPattern
        let fillReason = session.availability.patternFill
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
                                fillReason: fillReason,
                                onSelect: { store.selectedPatternID = pattern.id },
                                onFill: { fill(pattern) },
                                onRename: { beginRename(pattern) },
                                onDelete: { store.delete(id: pattern.id) }
                            )
                        }
                    }
                    .padding(Theme.space2)
                }
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            fillControls(problem: fillProblem)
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

    private func fillControls(problem: String?) -> some View {
        @Bindable var store = store
        return HStack(alignment: .top, spacing: Theme.space2) {
            VStack(alignment: .leading, spacing: Theme.space1) {
                Text("Scale").font(Theme.textLabel).foregroundStyle(Theme.muted)
                NumericField(value: $store.fillScale, range: 1...1000, unit: "%", width: 52, accessibilityName: "Scale")
                    .help("Set the pattern's size as a percentage of its original size.")
            }
            VStack(alignment: .leading, spacing: Theme.space1) {
                Text("Opacity").font(Theme.textLabel).foregroundStyle(Theme.muted)
                NumericField(value: $store.fillOpacity, range: 0...100, unit: "%", width: 46, accessibilityName: "Opacity")
                    .help("Set how strongly the pattern affects the target.")
            }
            VStack(alignment: .leading, spacing: Theme.space1) {
                Text("Mode").font(Theme.textLabel).foregroundStyle(Theme.muted)
                BlendModePicker(mode: $store.fillMode)
            }
        }
        .padding(.horizontal, Theme.space2)
        .padding(.vertical, Theme.space1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bg)
        .disabled(because: problem)
    }

    private func fill(_ pattern: ChromaCore.Pattern) {
        if let reason = session.availability.patternFill { session.showMessage(reason); return }
        store.selectedPatternID = pattern.id
        session.fillSelection(with: pattern, scale: store.fillScale, opacity: Float(store.fillOpacity / 100),
                              blendMode: store.fillMode)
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
                if let selected { fill(selected) }
            }
            .buttonStyle(OptionButtonStyle())
            .help("Fill the selection or active paint target with “\(selected?.name ?? "Pattern")”")
            .disabled(because: fillProblem)

            Button {
                session.promptDefinePattern(into: store)
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .help("Define a pattern from the selection or active layer")
            .disabled(because: defineProblem)
            .accessibilityLabel("Define pattern")

            Button {
                if let selected { store.delete(id: selected.id) }
            } label: {
                Image(systemName: "trash").font(.system(size: 11))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .help("Delete the selected pattern.")
            .disabled(because: selected == nil ? "Select a pattern to delete." : nil)
            .accessibilityLabel("Delete selected pattern")

            Menu {
                if let selected {
                    Button("Fill with “\(selected.name)”") { fill(selected) }
                        .disabledMenuItem(because: fillProblem)
                        .keepsHelpInMenuWithHelp()
                    Button("Rename “\(selected.name)”…") { beginRename(selected) }
                    Button("Delete “\(selected.name)”", role: .destructive) { store.delete(id: selected.id) }
                    Divider()
                }
                Button("Define Pattern…") { session.promptDefinePattern(into: store) }
                    .disabledMenuItem(because: defineProblem)
                    .keepsHelpInMenuWithHelp()
                Button("Restore Default Patterns") { store.restoreDefaults() }
            } label: {
                // The label goes on the image: the menu's own doesn't replace the symbol's.
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.fg)
                    .accessibilityLabel("Pattern actions")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help("Pattern actions")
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
    let fillReason: String?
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
        .simultaneousGesture(TapGesture(count: 2).onEnded { onFill() })
        .onHover { hovering = $0 }
        .help("\(pattern.name) (\(pattern.width) × \(pattern.height) px)")
        .accessibilityLabel("\(pattern.name), \(pattern.width) by \(pattern.height) pixels")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Fill selection or layer", action: onFill)
                .disabledMenuItem(because: fillReason)
            Divider()
            Button("Rename…", action: onRename)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
