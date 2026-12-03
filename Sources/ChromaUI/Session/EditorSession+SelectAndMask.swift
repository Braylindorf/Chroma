import ChromaCore
import ChromaTools

/// Where Select and Mask puts its result (Output To).
enum SelectAndMaskOutput: String, CaseIterable, Hashable, Sendable {
    case selection, layerMask, newLayer, newLayerWithMask

    var title: String {
        switch self {
        case .selection: "Selection"
        case .layerMask: "Layer Mask"
        case .newLayer: "New Layer"
        case .newLayerWithMask: "New Layer with Layer Mask"
        }
    }
}

extension EditorSession {
    /// Why `output` can't be used for `doc` (nil: it can). Pass `snapshot` from a view body.
    func selectAndMaskReason(_ output: SelectAndMaskOutput, in doc: Document) -> String? {
        if doc.selection == nil { return "Make a selection first." }
        let a = Availability(doc: doc, session: self)
        switch output {
        case .selection:
            return nil
        case .layerMask, .newLayerWithMask:
            return a.needsLayer
        case .newLayer:
            if let reason = a.copy { return reason }
            if doc.activeLayer?.raster?.surface.format == .rgba16u {
                return "Use New Layer with Layer Mask for a 16-bit layer."
            }
            return InkOperation.clipboard.reason(mode: doc.colorMode, depth: doc.bitDepth)
        }
    }

    /// Select ▸ Select and Mask… OK: refines the selection and sends it to `output` as one history step.
    /// Every output but Selection deselects, and the two New Layer outputs hide the source layer.
    func applySelectAndMask(_ refinement: SelectionRefinement, output: SelectAndMaskOutput) {
        endPendingToolEdits()
        if let reason = selectAndMaskReason(output, in: document) { showMessage(reason); return }
        guard let source = document.selection else { return }
        let refined = SelectionOps.refine(source, refinement)
        let name = "Select and Mask"
        let size = document.size
        switch output {
        case .selection:
            setSelection(refined, name: name)
        case .layerMask:
            guard let id = document.activeLayerID else { return }
            perform(name) { d in
                let exact = d.pixelFormat == .rgba16u
                d.updateLayer(id) { l in
                    var mask = LayerMask(size: size, fill: 0)
                    mask.buffer = refined.mask
                    if exact || l.raster?.surface.format == .rgba16u { mask.promoteTo16Bit() }
                    l.mask = mask
                }
                d.selection = nil
            }
        case .newLayerWithMask:
            guard let layer = document.activeLayer else { return }
            var copy = Self.reidentified(layer)
            copy.name = layer.name + " copy"
            if document.exact16BitEditingUnavailableReason == nil { copy.convertRasters(to: document.pixelFormat) }
            var mask = LayerMask(size: size, fill: 0)
            mask.buffer = refined.mask
            if document.pixelFormat == .rgba16u || copy.raster?.surface.format == .rgba16u { mask.promoteTo16Bit() }
            copy.mask = mask
            perform(name) { d in
                d.insert(copy, above: layer.id)
                d.updateLayer(layer.id) { $0.isVisible = false }
                d.setActiveLayer(copy.id)
                d.selection = nil
            }
        case .newLayer:
            guard let layer = document.activeLayer, let raster = layer.raster else { return }
            guard let (buffer, origin) = PixelOps.copy(raster, canvas: size, selection: refined) else {
                showMessage("The refined selection holds no pixels of “\(layer.name)”.")
                return
            }
            let copy = Layer.pixels(document.nextLayerName(), buffer: buffer, at: origin, format: document.pixelFormat)
            perform(name) { d in
                d.insert(copy, above: layer.id)
                d.updateLayer(layer.id) { $0.isVisible = false }
                d.setActiveLayer(copy.id)
                d.selection = nil
            }
        }
    }
}
