// The Swatches panel: named colors in collapsible groups, kept in `SwatchStore`.
import ChromaCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Swatches are sRGB colors (see `InterfaceColors`) and the chips show them as sRGB, so the panel redraws for a change
/// to the swatches and never for one to the document.
public struct SwatchesPanel: View {
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var app
    @State private var naming: SwatchNaming?
    @State private var name = ""
    @State private var deletingGroup: SwatchGroup?
    @State private var height: CGFloat = 0
    public init() {}

    public var body: some View {
        let store = app.swatchStore
        VStack(spacing: 0) {
            ScrollView {
                if store.groups.isEmpty {
                    EmptyNote(text: "No swatches. Press + to add the foreground color.").padding(Theme.space3)
                } else {
                    SwatchGrid(store: store, minHeight: height, rename: begin, deleteGroup: delete)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer(store)
        }
        .background(Theme.surface)
        .popover(item: $naming, arrowEdge: .bottom) { item in
            PresetNamePopover(title: item.title, actionTitle: item.actionTitle, name: $name,
                              onConfirm: { item.apply(name, to: store); naming = nil }, onCancel: { naming = nil })
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Group", role: .destructive) {
                if let g = deletingGroup { store.deleteGroup(g.id) }
                deletingGroup = nil
            }
            Button("Cancel", role: .cancel) { deletingGroup = nil }
        } message: {
            Text("You can’t undo this.")
        }
    }

    private func footer(_ store: SwatchStore) -> some View {
        HStack(spacing: Theme.space1) {
            Spacer(minLength: 0)
            Button {
                session?.finishColorSamples()
                session?.finishForegroundInkSample()
                store.add(app.foregroundSwatch(in: session))
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .help("Add the foreground color to the last group")
            .accessibilityLabel("New Swatch")
            Button { begin(.newGroup, store.nextGroupName) } label: {
                Image(systemName: "folder.badge.plus").font(.system(size: 11))
            }
            .buttonStyle(ChromaIconButtonStyle(size: 22))
            .help("Add a group of swatches")
            .accessibilityLabel("New Group")
            Menu {
                RestoreDefaultSwatches(store: store).keepsHelpInMenuWithHelp()
            } label: {
                // The label goes on the image: the menu's own doesn't replace the symbol's.
                Image(systemName: "ellipsis.circle").font(.system(size: 11)).foregroundStyle(Theme.fg)
                    .accessibilityLabel("Swatch actions")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .help("Swatch actions")
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(Theme.bg)
    }

    private var deleteTitle: String {
        guard let g = deletingGroup else { return "" }
        return "Delete “\(g.name)” and its \(g.swatches.count == 1 ? "swatch" : "\(g.swatches.count) swatches")?"
    }

    private func begin(_ item: SwatchNaming, _ current: String) {
        name = current
        naming = item
    }

    private func delete(_ group: SwatchGroup) {
        if group.swatches.isEmpty { app.swatchStore.deleteGroup(group.id) } else { deletingGroup = group }
    }
}

struct RestoreDefaultSwatches: View {
    let store: SwatchStore
    var body: some View {
        Button("Restore Defaults") { store.restoreDefaults() }
            .disabledMenuItem(because: store.hasAllDefaults ? "No default swatch is missing." : nil)
    }
}

/// What the name popover is naming.
private enum SwatchNaming: Identifiable, Hashable {
    case swatch(SwatchItem.ID), group(SwatchGroup.ID), newGroup

    var id: Self { self }
    var title: String {
        switch self { case .swatch: "Rename Swatch"; case .group: "Rename Group"; case .newGroup: "New Group" }
    }
    var actionTitle: String { self == .newGroup ? "Add" : "Rename" }

    func apply(_ name: String, to store: SwatchStore) {
        switch self {
        case .swatch(let id): store.rename(id, to: name)
        case .group(let id): store.renameGroup(id, to: name)
        case .newGroup: store.addGroup(name: name)
        }
    }
}

extension AppModel {
    /// Makes a swatch the foreground or background color: the document converts it into its working profile,
    /// 8- and 16-bit Grayscale makes it a gray code when painting, and a CMYK pixel target separates it into an ink recipe.
    func useSwatch(_ swatch: RGBA, target: ColorTarget, in session: EditorSession?) {
        if let session, session.paintsWithInks {
            session.setInk(separating: swatch, target: target)
            return
        }
        let value = session?.layerRows.document.profile.interface.fromSwatch(swatch) ?? swatch
        if target == .background { backgroundColor = value } else { foregroundColor = value }
    }

    /// The foreground color as an sRGB swatch (an ink recipe's preview in CMYK).
    func foregroundSwatch(in session: EditorSession?) -> RGBA {
        if let session, session.paintsWithInks, let inks = session.activeInkSwatches { return inks.foregroundRGB }
        return session?.layerRows.document.profile.interface.toSwatch(foregroundColor) ?? foregroundColor
    }
}

private extension EditorSession {
    var paintsWithInks: Bool { menuFacts.colorMode == .cmyk && paintTarget == .pixels }
}

// MARK: - Grid

/// The groups: a header that opens and closes each one over its swatches. Swatches drag within and between groups.
private struct SwatchGrid: View {
    let store: SwatchStore
    /// The panel's own height, so a drop below the last group still lands in it.
    let minHeight: CGFloat
    let rename: (SwatchNaming, String) -> Void
    let deleteGroup: (SwatchGroup) -> Void
    @State private var drop = SwatchDropState()

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: SwatchLayout.tile, maximum: SwatchLayout.tile), spacing: SwatchLayout.gap)],
                  alignment: .leading, spacing: SwatchLayout.gap) {
            ForEach(store.groups) { group in
                Section {
                    if group.isExpanded {
                        ForEach(group.swatches) { SwatchTile(swatch: $0, store: store, rename: rename).equatable() }
                    }
                } header: {
                    SwatchGroupHeader(group: group, store: store, rename: rename, delete: deleteGroup)
                }
            }
        }
        .padding(SwatchLayout.inset)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { drop.width = $0 }
        .onDrop(of: [.chromaSwatch], delegate: SwatchDropDelegate(store: store, state: drop))
        .overlay(alignment: .topLeading) { SwatchDropMark(state: drop) }
    }
}

private struct SwatchGroupHeader: View {
    let group: SwatchGroup
    let store: SwatchStore
    let rename: (SwatchNaming, String) -> Void
    let delete: (SwatchGroup) -> Void

    var body: some View {
        Button { store.setExpanded(!group.isExpanded, group: group.id) } label: {
            HStack(spacing: Theme.space1) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(group.isExpanded ? 90 : 0))
                    .frame(width: 12)
                Text(group.name).font(Theme.textHeading).foregroundStyle(Theme.fg).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: Theme.space2)
                if group.swatches.isEmpty { Text("Empty").font(Theme.textLabel).foregroundStyle(Theme.muted) }
            }
            .frame(height: SwatchLayout.header)
            .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle())
        .help("\(group.isExpanded ? "Hide" : "Show") the swatches in “\(group.name)”")
        .accessibilityLabel(group.name)
        .accessibilityValue(group.swatches.isEmpty ? "Empty" : group.isExpanded ? "Expanded" : "Collapsed")
        .contextMenu {
            Button("Rename…") { rename(.group(group.id), group.name) }
            Button(group.swatches.isEmpty ? "Delete" : "Delete…", role: .destructive) { delete(group) }
        }
    }
}

/// Equatable so a change to one swatch leaves the others alone.
private struct SwatchTile: View, Equatable {
    let swatch: SwatchItem
    let store: SwatchStore
    let rename: (SwatchNaming, String) -> Void
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var app

    nonisolated static func == (a: Self, b: Self) -> Bool { a.swatch == b.swatch && a.store === b.store }

    var body: some View {
        Button { use(.foreground) } label: {
            ColorChip(swatch.color, radius: Theme.radiusSmall).frame(width: SwatchLayout.tile - 4, height: SwatchLayout.tile - 4)
        }
        .buttonStyle(ChromaIconButtonStyle(size: SwatchLayout.tile))
        .highPriorityGesture(TapGesture().modifiers(.option).onEnded { use(.background) })
        .onDrag { store.beginDrag(swatch.id) } preview: { ColorChip(swatch.color).frame(width: SwatchLayout.tile, height: SwatchLayout.tile) }
        .help("\(swatch.title). Click for foreground, ⌥-click for background.")
        .accessibilityLabel(swatch.title)
        .accessibilityAction(named: "Use as Background Color") { use(.background) }
        .contextMenu { SwatchMenu(swatch: swatch, store: store, rename: rename) }
    }

    private func use(_ target: ColorTarget) { app.useSwatch(swatch.color, target: target, in: session) }
}

private struct SwatchMenu: View {
    let swatch: SwatchItem
    let store: SwatchStore
    let rename: (SwatchNaming, String) -> Void

    var body: some View {
        if let at = store.location(of: swatch.id) {
            let group = store.groups[at.group]
            Button("Rename…") { rename(.swatch(swatch.id), swatch.name) }
            Button("Delete", role: .destructive) { store.delete(swatch.id) }
            Divider()
            Button("Move Left") { store.move(swatch.id, to: group.id, at: at.index - 1) }
                .disabledMenuItem(because: at.index == 0 ? "This is the first swatch in its group." : nil)
            Button("Move Right") { store.move(swatch.id, to: group.id, at: at.index + 2) }
                .disabledMenuItem(because: at.index == group.swatches.count - 1 ? "This is the last swatch in its group." : nil)
            // A disabled submenu still opens, so with nowhere to move to this is an item.
            if store.groups.count < 2 {
                Button("Move to Group") {}.disabledMenuItem(because: "There is no other group.")
            } else {
                Menu("Move to Group") {
                    ForEach(store.groups.filter { $0.id != group.id }) { other in
                        Button(other.name) { store.move(swatch.id, to: other.id) }
                    }
                }
            }
        }
    }
}

// MARK: - Dragging

extension UTType {
    /// A swatch being dragged within the app (`SwatchStore.draggedID`).
    static let chromaSwatch = UTType(exportedAs: "com.bsuite.chroma.swatch")
}

extension SwatchStore {
    /// What a drag of a swatch carries. Nothing outside the app can take it.
    func beginDrag(_ id: SwatchItem.ID) -> NSItemProvider {
        draggedID = id
        let provider = NSItemProvider(), data = Data(id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.chromaSwatch.identifier, visibility: .ownProcess) { done in
            done(data, nil)
            return nil
        }
        return provider
    }
}

/// Where a dragged swatch would land, and what shows it: a bar between swatches, or a header with none showing.
struct SwatchSlot: Equatable {
    var group: SwatchGroup.ID
    /// Nil at the end of the group.
    var index: Int?
    var mark: CGRect
    var isHeader = false
}

/// Where `SwatchGrid` puts its headers and swatches, so one drop target serves every swatch.
struct SwatchLayout {
    static let tile: CGFloat = 22, gap = Theme.space1, inset = Theme.space3, header = Theme.rowHeight
    static let pitch = tile + gap

    var groups: [SwatchGroup]
    var width: CGFloat

    private var columns: Int { max(1, Int((width - 2 * Self.inset + Self.gap) / Self.pitch)) }

    func slot(at point: CGPoint) -> SwatchSlot? {
        var top = Self.inset
        for group in groups {
            let count = group.isExpanded ? group.swatches.count : 0
            let rows = (count + columns - 1) / columns
            let first = top + Self.header + Self.gap
            let next = first + CGFloat(rows) * Self.pitch
            defer { top = next }
            guard point.y < next - Self.gap / 2 || group.id == groups.last?.id else { continue }
            if count == 0 {
                let mark = CGRect(x: Self.inset, y: top, width: max(0, width - 2 * Self.inset), height: Self.header)
                return SwatchSlot(group: group.id, mark: mark, isHeader: true)
            }
            let row: Int, column: Int
            if point.y < first {
                (row, column) = (0, 0)
            } else {
                row = min(rows - 1, Int((point.y - first) / Self.pitch))
                let inRow = min(columns, count - row * columns)
                column = point.y < next ? clamp(Int(((point.x - Self.inset) / Self.pitch).rounded()), 0, inRow) : inRow
            }
            let mark = CGRect(x: Self.inset + CGFloat(column) * Self.pitch - Self.gap / 2 - 1, y: first + CGFloat(row) * Self.pitch, width: 2, height: Self.tile)
            return SwatchSlot(group: group.id, index: row * columns + column, mark: mark)
        }
        return nil
    }
}

/// Only `SwatchDropMark` observes the slot, so a drag redraws the mark and no swatch.
@Observable
private final class SwatchDropState {
    var slot: SwatchSlot?
    @ObservationIgnored var width: CGFloat = 0
}

private struct SwatchDropMark: View {
    let state: SwatchDropState
    var body: some View {
        if let slot = state.slot {
            RoundedRectangle(cornerRadius: slot.isHeader ? Theme.radiusSmall : 1)
                .fill(slot.isHeader ? Theme.selectedTint : Theme.accent)
                .frame(width: slot.mark.width, height: slot.mark.height)
                .offset(x: slot.mark.minX, y: slot.mark.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct SwatchDropDelegate: DropDelegate {
    let store: SwatchStore
    let state: SwatchDropState

    private func show(_ slot: SwatchSlot?) { if state.slot != slot { state.slot = slot } }
    private func slot(_ info: DropInfo) -> SwatchSlot? { SwatchLayout(groups: store.groups, width: state.width).slot(at: info.location) }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.chromaSwatch]) && store.draggedID != nil }
    func dropEntered(info: DropInfo) { show(slot(info)) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        show(slot(info))
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { show(nil) }
    func performDrop(info: DropInfo) -> Bool {
        defer { show(nil); store.draggedID = nil }
        guard let id = store.draggedID, let slot = slot(info) else { return false }
        store.move(id, to: slot.group, at: slot.index)
        return true
    }
}
