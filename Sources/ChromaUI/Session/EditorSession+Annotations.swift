// Commands for the annotation tools' options bar: Color Sampler's Clear All, the Ruler's Clear and Straighten
// Layer, and Slice Select's Delete, name and bounds. Each document change is one history step.
import ChromaCore
import ChromaTools
import Foundation

extension EditorSession {
    /// The Ruler's instance for this document (its line is session state).
    var rulerTool: RulerTool? { tool(for: .ruler) as? RulerTool }
    /// The Slice Select instance, which holds the selected slice.
    var sliceSelectTool: SliceSelectTool? { tool(for: .sliceSelect) as? SliceSelectTool }

    // MARK: Color samplers

    func clearColorSamplers() {
        guard !snapshot.colorSamplers.isEmpty else { return }
        perform("Clear Color Samplers") { $0.colorSamplers.removeAll() }
        onOverlayInvalidate?()
    }

    // MARK: Ruler

    func clearRuler() {
        rulerTool?.clear(self)
    }

    /// Why Straighten Layer can't run now, or nil. The document checks run again when it is chosen.
    var straightenLayerUnavailableReason: String? {
        if let reason = inkReason(.rotate) { return reason }
        guard let line = rulerTool?.readout.measurement else { return "Drag with the Ruler to measure an angle first." }
        if line.straighteningRotation == nil { return "The measured line is already level." }
        return nil
    }

    /// Rotates the active layer so the ruler line is level with the nearest axis (Straighten
    /// Layer), as one history step, then clears the ruler.
    func straightenActiveLayer() {
        guard allows(.rotate) else { return }
        endPendingToolEdits()
        guard let ruler = rulerTool, let line = ruler.line, line.length > 0 else {
            showMessage("Drag with the Ruler to measure an angle first.")
            return
        }
        guard let degrees = line.straighteningRotation else { showMessage("The measured line is already level."); return }
        guard let layer = document.activeLayer else { showMessage("Select a layer to straighten."); return }
        // A group rotates every layer inside it, so a locked layer anywhere in it refuses the whole rotation.
        func locked(_ l: Layer) -> Layer? {
            if l.locks.contains(.position) || l.locks.contains(.pixels) { return l }
            for child in l.children ?? [] {
                if let blocker = locked(child) { return blocker }
            }
            return nil
        }
        if let blocker = locked(layer) {
            showMessage("“\(blocker.name)” is locked. Unlock its position and pixels to straighten it.")
            return
        }
        let staysPut = if case .patternFill(let fill) = layer.content { !fill.linkWithLayer } else {
            [.adjustment, .solidColor, .gradientFill].contains(layer.kind)
        }
        if staysPut {
            guard layer.mask != nil || layer.vectorMask != nil else {
                showMessage("“\(layer.name)” has no pixels to rotate.")
                return
            }
        }
        let id = layer.id, interpolation = options.selection.interpolation
        if mapCanvas("Straighten Layer", operation: .rotate, {
            ImageOps.rotatingLayer($0, id, degrees: degrees, interpolation: interpolation)
        }) {
            ruler.clear(self)
        }
    }

    // MARK: Slices

    /// The slice Slice Select has selected, from the committed structure.
    var selectedSlice: Slice? { sliceSelectTool?.selection.selected(in: snapshot) }

    func deleteSlice(_ id: UUID) {
        guard snapshot.slices.contains(where: { $0.id == id }) else { return }
        perform("Delete Slice") { $0.slices.removeAll { $0.id == id } }
        sliceSelectTool?.select(nil, self)
        onOverlayInvalidate?()
    }

    /// Sets a slice's export name; an empty name returns it to its number.
    func renameSlice(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? nil : trimmed
        guard let slice = snapshot.slices.first(where: { $0.id == id }), slice.name != value else { return }
        perform("Slice Options") { d in
            if let i = d.slices.firstIndex(where: { $0.id == id }) { d.slices[i].name = value }
        }
    }

    /// Sets a slice's bounds (clipped to the canvas; at least one pixel).
    func setSliceRect(_ id: UUID, _ rect: IntRect) {
        let clipped = rect.intersection(snapshot.bounds)
        guard !clipped.isEmpty, let slice = snapshot.slices.first(where: { $0.id == id }), slice.rect != clipped else { return }
        perform("Slice Options") { d in
            if let i = d.slices.firstIndex(where: { $0.id == id }) { d.slices[i].rect = clipped }
        }
        onOverlayInvalidate?()
    }
}
