// Session operations the panels and dialogs need, built on the shell's public API.
import ChromaCore
import ChromaTools
import Foundation

/// One visible row of the Layers panel.
struct LayerRowItem: Identifiable {
    var layer: Layer
    var depth: Int
    var parentID: LayerID?
    /// Index inside the parent's children (bottom-to-top).
    var index: Int
    var id: LayerID { layer.id }
}

extension ChromaDocument {
    /// Rows in panel order (top of the stack first), expanding open groups.
    func panelRows() -> [LayerRowItem] {
        var out: [LayerRowItem] = []
        func walk(_ list: [Layer], depth: Int, parent: LayerID?) {
            for (i, l) in list.enumerated().reversed() {
                out.append(LayerRowItem(layer: l, depth: depth, parentID: parent, index: i))
                if case .group(let g) = l.content, g.isExpanded { walk(g.children, depth: depth + 1, parent: l.id) }
            }
        }
        walk(layers, depth: 0, parent: nil)
        return out
    }
}

extension EditorSession {
    /// ⇧-click: selects every visible row between the active layer and `id`.
    func selectLayerRange(to id: LayerID) {
        endPendingToolEdits()
        let rows = document.panelRows().map(\.id)
        guard let a = document.activeLayerID.flatMap({ rows.firstIndex(of: $0) }), let b = rows.firstIndex(of: id) else {
            selectLayer(id); return
        }
        let range = rows[min(a, b)...max(a, b)]
        changeLayerFocus { d in
            d.selectedLayerIDs = Set(range)
            d.activeLayerID = id
        }
    }

    /// ⌥-click on the eye: show only this layer; ⌥-click again shows everything.
    func soloVisibility(_ id: LayerID) {
        endPendingToolEdits()
        var keep: Set<LayerID> = [id]
        var p = document.parentID(of: id)
        while let c = p { keep.insert(c); p = document.parentID(of: c) }
        func descendants(_ l: Layer) { for k in l.children ?? [] { keep.insert(k.id); descendants(k) } }
        if let l = document.layer(id) { descendants(l) }
        let others = document.allLayers.filter { !keep.contains($0.id) }
        let soloed = others.allSatisfy { !$0.isVisible } && document.layer(id)?.isVisible == true
        perform(soloed ? "Show All Layers" : "Show Only This Layer") { d in
            for l in others { d.updateLayer(l.id) { $0.isVisible = soloed } }
            for k in keep { d.updateLayer(k) { $0.isVisible = true } }
        }
    }

    func invertMask(_ id: LayerID) {
        perform("Invert Layer Mask") { d in
            d.updateLayer(id) { l in
                guard var m = l.mask else { return }
                m.invertCoverage()
                l.mask = m
            }
        }
    }

    /// ⌘-click on a mask thumbnail.
    func selectMaskPixels(_ id: LayerID) {
        endPendingToolEdits()
        guard let m = document.layer(id)?.mask else { return }
        guard allowsNewSelection() else { return }
        setSelection(SelectionOps.fromMask(m, canvas: document.size), name: "Load Selection")
    }

    /// Stroke with blend mode and opacity (Edit ▸ Stroke).
    func strokeSelection(width: Int, color: RGBA, location: StrokeLocation, blendMode: ChromaCore.BlendMode, opacity: Float) {
        endPendingToolEdits()
        if let reason = availability.stroke { showMessage(reason); return }
        guard opacity > 0 else { return }
        if paintTarget == .mask {
            recordingPaint(.color(document.constrainColor(color))) {
                editActiveMask("Stroke") { mask, d in
                    guard let selection = d.selection else { return false }
                    return try MaskPixelOps.stroke(&mask, canvas: d.size, selection: selection, width: width,
                                                   color: d.constrainColor(color), location: location,
                                                   opacity: opacity, blendMode: blendMode)
                }
            }
            return
        }
        guard let sel = document.selection else { return }
        recordingPaint(.color(document.constrainColor(color))) {
            editActivePixels("Stroke", allowsExact16: true) { r, d in
                PixelOps.stroke(&r, canvas: d.size, selection: sel, width: width, color: d.constrainColor(color),
                                location: location, opacity: opacity, blendMode: blendMode,
                                preserveTransparency: d.activeLayer?.locks.contains(.transparency) == true)
            }
        }
    }

    /// Why the active layer can't take a destructive pixel edit, or nil when it can.
    var pixelEditProblem: String? {
        guard let l = document.activeLayer else { return "Select a layer first." }
        guard l.kind == .pixels else { return "“\(l.name)” isn't a pixel layer. Rasterize it first." }
        if l.locks.contains(.pixels) { return "“\(l.name)” is locked." }
        if !l.isVisible { return "“\(l.name)” is hidden. Show it to edit its pixels." }
        return nil
    }

}
