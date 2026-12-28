// Vector mask commands. The menu bar, the layer row's context menu, its thumbnail, Properties, the path tools' options bar
// and the Paths panel all run these. `Availability` decides whether one can run and says why not.
import ChromaCore
import ChromaTools
import Foundation

extension EditorSession {
    /// Adds a vector mask that reveals everything.
    func addVectorMask(_ id: LayerID) {
        editVectorMask("Add Vector Mask", unless: { $0.addVectorMask(for: id) }) { d in
            try d.setVectorMask(VectorMask(path: VectorPath(name: "Vector Mask")), for: id)
        }
    }

    /// Masks the layer (the active one when nil) with its own copy of the active path. The path stays as it is.
    func addVectorMaskFromPath(_ layer: LayerID? = nil) {
        // Ending the contour being drawn can change the active layer and path, so both are read after it.
        endPreviewIfNeeded()
        endPendingToolEdits()
        let id = layer ?? document.activeLayerID
        if let reason = availability.addVectorMaskFromPath(for: id) { showMessage(reason); return }
        guard let id, var path = document.activePath else { return }
        path.id = UUID()
        guard let mask = VectorMask(path: path) else { showMessage("The path can’t be used as a vector mask."); return }
        editVectorMask("Add Vector Mask", unless: { _ in nil }) { try $0.setVectorMask(mask, for: id) }
    }

    func deleteVectorMask(_ id: LayerID) {
        PathTools.discardTransform(ofPath: id.raw, in: self)
        editVectorMask("Delete Vector Mask", unless: { $0.editVectorMask(for: id) }) { try $0.removeVectorMask(for: id) }
    }

    func toggleVectorMaskEnabled(_ id: LayerID) {
        let enabled = document.layer(id)?.vectorMask?.isEnabled != true
        editVectorMask(enabled ? "Enable Vector Mask" : "Disable Vector Mask", unless: { $0.editVectorMask(for: id) }) {
            try $0.setVectorMaskEnabled(enabled, for: id)
        }
    }

    func toggleVectorMaskLinked(_ id: LayerID) {
        let linked = document.layer(id)?.vectorMask?.isLinked != true
        editVectorMask(linked ? "Link Vector Mask" : "Unlink Vector Mask", unless: { $0.editVectorMask(for: id) }) {
            try $0.setVectorMaskLinked(linked, for: id)
        }
    }

    /// Replaces both masks with one layer mask that shows the same.
    func rasterizeVectorMask(_ id: LayerID) {
        editVectorMask("Rasterize Vector Mask", unless: { $0.rasterizeVectorMask(for: id) }) { try $0.rasterizeVectorMask(for: id) }
    }

    /// ⌘-click on a vector mask's thumbnail: its shape becomes the selection, whether the mask is on or off.
    func selectVectorMask(_ id: LayerID) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard allowsNewSelection() else { return }
        guard let mask = document.layer(id)?.vectorMask else { return }
        do {
            let selection = try SelectionOps.fromVectorMask(mask, canvas: document.size)
            guard !selection.isEmpty else { showMessage("The vector mask shows nothing on the canvas."); return }
            setSelection(selection, name: "Load Selection")
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    /// One undo step, or the reason there is none.
    private func editVectorMask(_ name: String, unless reason: (Availability) -> String?, _ edit: (inout Document) throws -> Void) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = reason(availability) { showMessage(reason); return }
        do { try performImmediately(name, edit) } catch { showMessage(error.localizedDescription) }
    }
}
