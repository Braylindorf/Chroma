// Layer ▸ Layer Style submenu, and the effect list shared by the Layers panel's fx button and context menu.
import ChromaCore
import SwiftUI

/// Layer ▸ Layer Style ▸ …  Reads `menuFacts.style` (observed, written only when an answer changes), so
/// commits that don't change what it shows don't rebuild the menu bar. Actions read the active layer when chosen.
struct LayerStyleMenu: View {
    let session: EditorSession?

    var body: some View {
        let facts = session?.menuFacts.style
        let problem: String? = session == nil ? "Open a document first." : facts?.problem
        let activeID: () -> LayerID? = { [weak session] in session?.document.activeLayerID }
        Menu("Layer Style") {
            Button("Blending Options…") { if let s = session, let id = activeID() { s.openLayerStyle(id) } }
                .disabled(facts?.hasActiveLayer != true)
            Divider()
            AddEffectItems(session: session, activeLayerID: activeID)
                .disabled(problem != nil)
            Divider()
            ActiveLayerStyleClipboardItems(session: session)
            Divider()
            Button("Global Light…") { session?.openGlobalLight() }
                .disabled(session == nil)
            Divider()
            Button(facts?.allEffectsHidden == true ? "Show All Effects" : "Hide All Effects") { session?.toggleAllEffects() }
                .disabled(!(facts?.hasStyledLayers ?? false))
        }
        .disabled(session == nil)
    }
}

/// One item per effect: opens the dialog on that effect and switches it on.
struct AddEffectItems: View {
    let session: EditorSession?
    /// Read when an item is chosen.
    let activeLayerID: () -> LayerID?

    init(session: EditorSession?, layerID: LayerID?) {
        self.session = session
        activeLayerID = { layerID }
    }
    init(session: EditorSession?, activeLayerID: @escaping () -> LayerID?) {
        self.session = session
        self.activeLayerID = activeLayerID
    }

    var body: some View {
        ForEach(LayerEffectKind.allCases) { k in
            Button(k.displayName + "…") {
                if let s = session, let id = activeLayerID() { s.openLayerStyle(id, page: .effect(k), enable: true) }
            }
        }
    }
}

/// Copy / Paste / Clear Layer Style for the active layer (menu bar), from `menuFacts.style`.
struct ActiveLayerStyleClipboardItems: View {
    let session: EditorSession?

    var body: some View {
        let copied = session?.app.copiedLayerStyle != nil
        let facts = session?.menuFacts.style
        Button("Copy Layer Style") { session?.copyLayerStyle() }
            .disabled(!(facts?.activeHasStyle ?? false))
        Button("Paste Layer Style") { session?.pasteLayerStyle() }
            .disabled(!copied || facts?.hasActiveLayer != true || facts?.problem != nil)
        Button("Clear Layer Style") { session?.clearLayerStyle() }
            .disabled(!(facts?.selectionHasStyle ?? false))
    }
}

/// Copy / Paste / Clear Layer Style for `layer` (the Layers panel's context menus pass the clicked layer
/// and select it first; the menu bar uses `ActiveLayerStyleClipboardItems`). Reads no document state, so
/// commits do not invalidate every row's context menu.
struct LayerStyleClipboardItems: View {
    let session: EditorSession?
    let layer: Layer?
    var selectFirst = true

    var body: some View {
        let copied = session?.app.copiedLayerStyle != nil
        let canTake = layer.map { session?.styleProblem($0) == nil } ?? false
        Button("Copy Layer Style") {
            guard let s = session, let l = layer else { return }
            if selectFirst { s.selectLayer(l.id) }
            s.copyLayerStyle()
        }
        .disabled(layer?.style == nil)
        Button("Paste Layer Style") {
            guard let s = session, let l = layer else { return }
            if selectFirst, !s.document.selectedLayerIDs.contains(l.id) { s.selectLayer(l.id) }
            s.pasteLayerStyle()
        }
        .disabled(!copied || !canTake)
        Button("Clear Layer Style") {
            guard let s = session, let l = layer else { return }
            if selectFirst, !s.document.selectedLayerIDs.contains(l.id) { s.selectLayer(l.id) }
            s.clearLayerStyle()
        }
        .disabled(selectFirst ? layer?.style == nil : !(session?.menuFacts.style.selectionHasStyle ?? false))
    }
}
