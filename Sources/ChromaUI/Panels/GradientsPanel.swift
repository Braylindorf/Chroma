import ChromaCore
import ChromaTools
import SwiftUI

/// Panel of gradient presets. Click applies a gradient to the Gradient tool; supports saving the current
/// gradient, renaming, deleting and restoring defaults (persisted app-wide).
public struct GradientsPanel: View {
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var app
    private var store: GradientPresetStore { app.gradientStore }

    @State private var selectedID: UUID?
    @State private var showingSavePopover = false
    @State private var saveName = ""
    @State private var renamingItem: GradientPresetItem?
    @State private var renameText = ""

    public init() {}

    private var activePreset: GradientPresetItem? {
        guard app.toolOptions.paint.gradientPreset == .custom else { return nil }
        let current = app.toolOptions.paint.customGradient
        if let selectedID, let item = store.presets.first(where: { $0.id == selectedID && $0.gradient == current }) {
            return item
        }
        return store.presets.first { $0.gradient == current }
    }

    public var body: some View {
        if let facts = session?.menuFacts, let reason = ToolID.gradient.unavailableReason(mode: facts.colorMode, depth: facts.bitDepth) {
            EmptyNote(text: reason).padding(Theme.space3)
        } else {
            // Stops are raw numbers: show them as the active document would paint them (sRGB with none open).
            presets.environment(\.documentColors, session?.layerRows.document.profile.interface ?? .sRGB)
        }
    }

    private var presets: some View {
        let active = activePreset
        return VStack(spacing: 0) {
            ScrollView {
                if store.presets.isEmpty {
                    EmptyNote(text: "No gradients. Press + to save the current gradient.")
                        .padding(Theme.space3)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 56, maximum: 88), spacing: Theme.space2)],
                        alignment: .leading,
                        spacing: Theme.space2
                    ) {
                        ForEach(store.presets) { item in
                            GradientPresetTile(
                                item: item,
                                isSelected: active?.id == item.id,
                                onSelect: {
                                    selectedID = item.id
                                    store.apply(item, to: app)
                                },
                                onRename: { beginRename(item) },
                                onDelete: { delete(item) }
                            )
                        }
                    }
                    .padding(Theme.space2)
                }
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer(active: active)
        }
        .background(Theme.surface)
        .popover(item: $renamingItem, arrowEdge: .bottom) { item in
            PresetNamePopover(
                title: "Rename Gradient",
                actionTitle: "Rename",
                name: $renameText,
                onConfirm: {
                    let wasActive = activePreset?.id == item.id
                    store.rename(id: item.id, to: renameText)
                    if wasActive, let updated = store.presets.first(where: { $0.id == item.id }) {
                        app.toolOptions.paint.customGradient = updated.gradient
                    }
                    renamingItem = nil
                },
                onCancel: { renamingItem = nil }
            )
        }
    }

    private func footer(active: GradientPresetItem?) -> some View {
        HStack(spacing: Theme.space1) {
            Text(active?.gradient.name ?? GradientPresetStore.currentToolGradient(for: app).name)
                .font(Theme.textLabel)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Theme.space1)
            Button {
                // The current gradient can use the foreground and background colors.
                session?.finishColorSamples()
                saveName = store.nextDefaultName()
                showingSavePopover = true
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .help("Save the current gradient as a preset")
            .accessibilityLabel("Save current gradient")
            .popover(isPresented: $showingSavePopover, arrowEdge: .top) {
                let current = GradientPresetStore.currentToolGradient(for: app)
                VStack(alignment: .leading, spacing: Theme.space2) {
                    Text("Save Gradient").font(Theme.textHeading).foregroundStyle(Theme.fg)
                    GradientPreview(gradient: current).frame(height: 22)
                    PresetNameFields(
                        actionTitle: "Save",
                        name: $saveName,
                        onConfirm: {
                            let added = store.add(current, name: saveName)
                            selectedID = added.id
                            store.apply(added, to: app)
                            showingSavePopover = false
                        },
                        onCancel: { showingSavePopover = false }
                    )
                }
                .padding(Theme.space3)
                .frame(width: 230)
            }

            Button {
                if let active { delete(active) }
            } label: {
                Image(systemName: "trash").font(.system(size: 11))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .disabled(because: active == nil ? "Select a gradient preset to delete." : nil)
            .accessibilityLabel("Delete selected gradient")

            Menu {
                if let active {
                    Button("Rename “\(active.gradient.name)”…") { beginRename(active) }
                    Button("Delete “\(active.gradient.name)”", role: .destructive) { delete(active) }
                    Divider()
                }
                Button("Restore Default Gradients") { store.restoreDefaults() }
            } label: {
                // The label goes on the image: the menu's own doesn't replace the symbol's.
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.fg)
                    .accessibilityLabel("Gradient preset actions")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help("Gradient preset actions")
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(Theme.bg)
    }

    private func beginRename(_ item: GradientPresetItem) {
        renameText = item.gradient.name
        renamingItem = item
    }

    private func delete(_ item: GradientPresetItem) {
        if selectedID == item.id { selectedID = nil }
        store.delete(id: item.id)
    }
}

private struct GradientPresetTile: View {
    let item: GradientPresetItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            GradientPreview(gradient: item.gradient)
                .frame(height: 30)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusSmall)
                        .strokeBorder(isSelected ? Theme.accent : (hovering ? Theme.muted : .clear),
                                      lineWidth: isSelected ? 2 : 1)
                )
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .help("\(item.gradient.name) — click to use with the Gradient tool")
        .accessibilityLabel(item.gradient.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Rename…", action: onRename)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

/// Shared compact popover used to rename a gradient or pattern preset.
struct PresetNamePopover: View {
    let title: String
    let actionTitle: String
    @Binding var name: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg)
            PresetNameFields(actionTitle: actionTitle, name: $name, onConfirm: onConfirm, onCancel: onCancel)
        }
        .padding(Theme.space3)
        .frame(width: 230)
    }
}

struct PresetNameFields: View {
    let actionTitle: String
    @Binding var name: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    private var canSubmit: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            TextField("Name", text: $name)
                .textFieldStyle(.plain)
                .font(Theme.textBody)
                .focused($focused)
                .onSubmit { if canSubmit { onConfirm() } }
                .padding(.horizontal, Theme.space2)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(focused ? Theme.accent : Theme.lineStrong, lineWidth: focused ? 1.5 : 1))
                .onAppear { focused = true }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(ChromaButtonStyle(.ghost))
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onConfirm)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .disabled(!canSubmit)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
