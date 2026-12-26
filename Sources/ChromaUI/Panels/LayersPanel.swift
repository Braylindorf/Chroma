// Layers panel: header (blend, opacity, fill, locks), layer tree, bottom bar.
//
// Observation: the panel reads `session.layerRows` (see `LayerRowModels.swift`), never the document. The
// header and bottom bar observe the active layer's summary; the list itself is AppKit (`LayersList.swift`).
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI
import UniformTypeIdentifiers

public struct LayersPanel: View {
    @Environment(EditorSession.self) private var session
    public init() {}

    public var body: some View {
        // Reads no rows: the list (AppKit) follows `layerRows` itself, so commits and selection don't
        // re-evaluate this body.
        let model = session.layerRows
        let _ = PerfSignpost.panels.emitEvent("LayersPanel.body")
        VStack(spacing: 0) {
            LayersHeaderBar(session: session)
            Rectangle().fill(Theme.line).frame(height: 1)
            LayersList(session: session)
            Rectangle().fill(Theme.line).frame(height: 1)
            LayersBottomBar(model: model)
                .padding(.horizontal, Theme.space1)
                .padding(.vertical, Theme.space1)
        }
        .background(Theme.surface)
    }
}

// MARK: - Header

/// What the Layers header shows (`LayersHeaderBar`). The header compares it per control, so selecting a layer
/// updates only the controls whose values differ; its controls act on the layer that is active when used.
struct LayersHeaderState: Equatable {
    var hasLayer = false
    var blendMode: LayerBlendMode = .normal
    var inkMode = false
    var isGroup = false
    var opacity: Float = 1
    var fillOpacity: Float = 1
    var fillUnavailable: String?
    var locks: LayerLocks = []

    init(_ a: ActiveLayerSummary?, inkMode: Bool = false) {
        self.inkMode = inkMode
        guard let a else { return }
        hasLayer = true
        blendMode = a.blendMode
        isGroup = a.isGroup
        opacity = a.opacity
        fillOpacity = a.fillOpacity
        fillUnavailable = a.isGroup || a.kind == .adjustment ? "Fill applies to layers with content." : nil
        locks = a.locks
    }
}

// MARK: - Bottom bar

/// What the bottom bar enables. Equal for any two plain pixel layers, so selecting one doesn't rebuild the
/// bar's two menus; buttons act on the layer that is active when they're used.
struct LayersBottomBarState: Equatable {
    var hasLayer: Bool
    var isAdjustment: Bool
    var hasMask: Bool
}

private struct LayersBottomBar: View {
    let model: LayerRowsModel

    var body: some View {
        let a = model.active
        LayersBottomBarContent(state: LayersBottomBarState(hasLayer: a != nil, isAdjustment: a?.kind == .adjustment,
                                                           hasMask: a?.hasMask == true),
                               model: model)
            .equatable()
    }
}

private struct LayersBottomBarContent: View, Equatable {
    let state: LayersBottomBarState
    let model: LayerRowsModel
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    static func == (a: Self, b: Self) -> Bool { a.state == b.state && a.model === b.model }

    var body: some View {
        let model = model
        let activeID: () -> LayerID? = { model.active?.id }
        let hasLayer = state.hasLayer
        let deleteReason = session.availability.deleteLayer
        HStack(spacing: Theme.space1) {
            Button { session.newLayer() } label: { Image(systemName: "plus.square") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("New layer").accessibilityLabel("New layer")
            Button { session.newGroup() } label: { Image(systemName: "folder.badge.plus") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("New group").accessibilityLabel("New group")
            Menu {
                Button("Blending Options…") { if let id = activeID() { session.openLayerStyle(id) } }
                Divider()
                AddEffectItems(session: session, activeLayerID: activeID)
                    .disabled(!hasLayer || state.isAdjustment)
            } label: {
                Text("fx").font(.system(size: 14, weight: .semibold, design: .serif).italic())
            }
            .menuStyle(.button)
            .buttonStyle(ChromaIconButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(because: session.inkReason(.layerEffects) ?? (!hasLayer ? "Select a layer to add effects." : nil))
            .help(session.inkReason(.layerEffects) ?? (!hasLayer ? "Select a layer to add effects." : "Add a layer style"))
            .accessibilityLabel("Add a layer style")
            Button {
                if let id = activeID() { session.addMask(id, .revealSelectionOrAll) }
            } label: { Image(systemName: "circle.rectangle.filled.pattern.diagonalline") }
                .buttonStyle(ChromaIconButtonStyle())
                .accessibilityLabel("Add layer mask")
                .disabled(because: !hasLayer ? "Select a layer to add a mask." : (state.hasMask ? "This layer already has a mask." : nil))
                .help(!hasLayer ? "Select a layer to add a mask." : (state.hasMask ? "This layer already has a mask." : "Add layer mask"))
            Menu {
                Button("Solid Color") {
                    session.finishColorSamples()
                    session.addSolidColorLayer(session.document.grayCodeFromInterface(app.foregroundColor))
                }
                Button("Gradient") { session.addGradientFillLayer() }
                Button("Pattern") { session.addPatternFillLayer() }
                    .disabledMenuItem(because: session.newPatternFillReason)
                    .keepsHelpInMenuWithHelp()
                Divider()
                ForEach(Array(AdjustmentKind.menuSections.enumerated()), id: \.offset) { i, section in
                    if i > 0 { Divider() }
                    ForEach(section.filter(\.supportsLayer)) { k in
                        Button(k.displayName) {
                            session.addAdjustmentLayer(k.defaultValue, clipToBelow: ClickModifiers.option)
                        }
                    }
                }
            } label: {
                Image(systemName: "circle.lefthalf.filled")
            }
            .menuStyle(.button)
            .buttonStyle(ChromaIconButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(because: session.inkReason(.adjustmentLayer))
            .help(session.inkReason(.adjustmentLayer) ?? "New fill or adjustment layer. Hold Option when choosing an adjustment to clip it.")
            .accessibilityLabel("New fill or adjustment layer")
            LayerLockButton(model: model)
            Spacer()
            Button { session.deleteSelectedLayers() } label: { Image(systemName: "trash") }
                .buttonStyle(ChromaIconButtonStyle())
                .accessibilityLabel("Delete layer")
                .disabled(deleteReason != nil)
                .help(deleteReason ?? "Delete layer")
        }
    }
}

/// Locks or unlocks the active layer. Its own view so a lock change re-renders only this button, not the
/// bar's menus.
private struct LayerLockButton: View {
    let model: LayerRowsModel
    @Environment(EditorSession.self) private var session

    var body: some View {
        let a = model.active
        let locked = a.map { !$0.locks.isEmpty } ?? false
        let reason: String? = a == nil ? "Select a layer to lock or unlock it." : nil
        Button {
            guard let a = model.active else { return }
            session.setLocks(a.id, a.locks.isEmpty ? .all : [])
        } label: { Image(systemName: locked ? "lock.fill" : "lock.open") }
            .buttonStyle(ChromaIconButtonStyle(isSelected: locked))
            .accessibilityLabel(locked ? "Unlock layer" : "Lock layer")
            .accessibilityValue(locked ? "Locked" : "Unlocked")
            .disabled(because: reason)
            .help(reason ?? (locked ? "Unlock layer" : "Lock layer"))
    }
}

// MARK: - Drag and drop

/// Where a dragged layer would land, relative to the row under the pointer.
struct LayerDropTarget: Equatable {
    enum Zone { case above, below, into }
    var row: LayerID
    var zone: Zone
}
