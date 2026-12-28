import ChromaCore
import ChromaRender
import ChromaTools
import Foundation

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

    nonisolated var copiesLayer: Bool { self == .newLayer || self == .newLayerWithMask }
}

extension EditorSession {
    /// Why `output` can't be used for `doc` (nil: it can). Pass `snapshot` from a view body.
    func selectAndMaskReason(_ output: SelectAndMaskOutput, in doc: Document) -> String? {
        guard doc.selection?.isEmpty == false else { return "Make a selection first." }
        let a = Availability(doc: doc, session: self)
        if output == .layerMask || output == .newLayerWithMask,
           let layer = doc.activeLayer, let reason = a.newLayerMask(for: layer) { return reason }
        switch output {
        case .selection:
            return nil
        case .layerMask:
            if let layer = doc.activeLayer, layer.locks.contains(.pixels) { return "“\(layer.name)” is locked." }
            return a.needsLayer
        case .newLayerWithMask:
            return a.needsLayer
        case .newLayer:
            return InkOperation.selectAndMaskLayer.reason(mode: doc.colorMode, depth: doc.bitDepth) ?? a.copy
        }
    }

    /// Synchronous entry point for basic refinement.
    func applySelectAndMask(_ refinement: SelectionRefinement, output: SelectAndMaskOutput) {
        guard refinement.radius <= 0 || !refinement.radius.isFinite else {
            Task { await applySelectAndMaskInBackground(refinement, output: output) }
            return
        }
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = selectAndMaskReason(output, in: document) { showMessage(reason); return }
        do {
            let result = try SelectAndMaskWork.prepare(document, refinement: refinement, output: output, amount: 0)
            installSelectAndMask(result)
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    /// Prepares the output on a document snapshot; only installation and history run on the main actor.
    @discardableResult
    func applySelectAndMaskInBackground(_ refinement: SelectionRefinement, strokes: SelectionEdgeStrokes = SelectionEdgeStrokes(),
                                        output: SelectAndMaskOutput, amount: Double = 0) async -> Bool {
        guard !Task.isCancelled,
              let work = startSelectAndMask(refinement, strokes: strokes, output: output, amount: amount) else { return false }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Captures the document at dispatch so changes made while the task is queued invalidate the result too.
    func startSelectAndMask(_ refinement: SelectionRefinement, strokes: SelectionEdgeStrokes = SelectionEdgeStrokes(),
                            output: SelectAndMaskOutput, amount: Double = 0) -> Task<Bool, Never>? {
        endPreviewIfNeeded()
        endPendingToolEdits()
        let original = document
        if let reason = selectAndMaskReason(output, in: original)
            ?? (SelectAndMaskWork.detectsEdge(refinement, strokes) ? SelectAndMaskWork.edgeReason(output, in: original) : nil)
            ?? (amount > 0 ? SelectAndMaskWork.colorReason(output, in: original) : nil) {
            showMessage(reason)
            return nil
        }
        let revision = documentRevision
        let work = Task.detached(priority: .userInitiated) {
            try SelectAndMaskWork.prepare(original, refinement: refinement, strokes: strokes, output: output, amount: amount)
        }
        return Task {
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                endPendingToolEdits()
                guard documentRevision == revision, !isPreviewing else {
                    showMessage("The document changed during Select and Mask. Try again.")
                    return false
                }
                installSelectAndMask(result)
                return true
            } catch is CancellationError {
                return false
            } catch {
                showMessage(error.localizedDescription)
                return false
            }
        }
    }

    private func installSelectAndMask(_ result: Document) {
        performImmediately("Select and Mask", constrainingEdits: false) { $0 = result }
    }
}

nonisolated enum SelectAndMaskWork {
    struct Unavailable: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func detectsEdge(_ refinement: SelectionRefinement, _ strokes: SelectionEdgeStrokes) -> Bool {
        (refinement.radius.isFinite && refinement.radius > 0) || strokes.adds
    }

    static func edgeReason(_ output: SelectAndMaskOutput, in document: Document) -> String? {
        if document.selection?.isEmpty != false { return "Make a selection first." }
        if document.colorMode == .cmyk && (document.cmykProfile == nil || document.inkFormat == nil) {
            return "Edge detection needs a native CMYK profile and ink format."
        }
        if output != .selection {
            guard let layer = document.activeLayer else { return "Select a layer first." }
            if case .adjustment = layer.content { return "Edge detection needs a layer with an image." }
        }
        return nil
    }

    static func colorReason(_ output: SelectAndMaskOutput, in document: Document) -> String? {
        guard output.copiesLayer else { return "Choose a new layer output to decontaminate colors." }
        if let reason = edgeReason(output, in: document) { return reason }
        guard let layer = document.activeLayer, layer.kind == .pixels,
              layer.raster != nil || (output == .newLayerWithMask && layer.inkRaster != nil) else {
            return "Decontaminate Colors needs a supported pixel layer."
        }
        if document.colorMode == .bitmap { return "Decontaminate Colors needs more than 1 bit per channel." }
        return nil
    }

    /// Sample the same pixels that will receive the mask. The old mask is replaced by the command.
    static func guideDocument(_ original: Document, output: SelectAndMaskOutput) -> Document {
        guard output != .selection, var layer = original.activeLayer else { return original }
        var document = original
        layer.isVisible = true
        layer.isClippingMask = false
        layer.opacity = 1
        layer.fillOpacity = 1
        layer.knockout = .none
        layer.blendMode = .normal
        layer.mask = nil
        layer.style = nil
        document.layers = [layer]
        return document
    }

    /// The longer side of the picture that gives a painted area its colors when no edge is near.
    static let distantPictureSide = 1024

    static func prepare(_ document: Document, refinement: SelectionRefinement, strokes: SelectionEdgeStrokes = SelectionEdgeStrokes(),
                        output: SelectAndMaskOutput, amount: Double) throws -> Document {
        try Task.checkCancellation()
        guard let source = document.selection, !source.isEmpty else { throw Unavailable(message: "Make a selection first.") }
        let detectsEdge = detectsEdge(refinement, strokes)
        let colors = amount.isFinite && amount > 0
        if let reason = (detectsEdge ? edgeReason(output, in: document) : nil)
            ?? (colors ? colorReason(output, in: document) : nil)
            ?? (output == .newLayer ? InkOperation.selectAndMaskLayer.reason(mode: document.colorMode, depth: document.bitDepth) : nil) {
            throw Unavailable(message: reason)
        }
        let refined: Selection
        if detectsEdge {
            let guide = guideDocument(document, output: output)
            let compositor = Compositor()
            refined = try SelectionOps.refine(source, refinement, strokes: strokes, guide: { region in
                try compositor.foregroundAnalysisImage(guide, in: region, maxDimension: max(region.width, region.height))
            }, overview: { try compositor.foregroundAnalysisImage(guide, in: $0, maxDimension: distantPictureSide) }).selection
        } else {
            refined = SelectionOps.refine(source, refinement)
        }
        try Task.checkCancellation()
        var edited = document
        if output == .selection {
            edited.selection = refined.isEmpty ? nil : refined
            _ = edited.constrainEdits(since: document)
            return edited
        }
        guard let layer = document.activeLayer else { throw Unavailable(message: "Select a layer first.") }
        if output == .layerMask {
            if layer.locks.contains(.pixels) { throw Unavailable(message: "“\(layer.name)” is locked.") }
            let next = mask(refined, format: document.pixelFormat, layer: layer)
            edited.updateLayer(layer.id) { $0.mask = next }
        } else {
            let copy = try copyLayer(layer, in: document, selection: refined, refinement: refinement, strokes: strokes, output: output,
                                     detectsEdge: detectsEdge, colorAmount: colors ? amount : 0)
            edited.insert(copy, above: layer.id)
            edited.updateLayer(layer.id) { $0.isVisible = false }
            edited.setActiveLayer(copy.id)
        }
        edited.selection = nil
        if !colors { _ = edited.constrainEdits(since: document) }
        try Task.checkCancellation()
        return edited
    }

    private static func copyLayer(_ layer: Layer, in document: Document, selection: Selection, refinement: SelectionRefinement,
                                  strokes: SelectionEdgeStrokes, output: SelectAndMaskOutput, detectsEdge: Bool, colorAmount: Double) throws -> Layer {
        var copy = layer
        if colorAmount > 0 {
            try SelectionOps.decontaminate(&copy, selection: selection, refinement: refinement, strokes: strokes, amount: colorAmount)
        }
        if output == .newLayer {
            let selected: RasterContent?
            if let raster = copy.raster {
                selected = detectsEdge || colorAmount > 0
                    ? try SelectionOps.copyRefinedRaster(raster, selection: selection)
                    : PixelOps.copyRaster(raster, canvas: document.size, selection: selection, format: document.pixelFormat)
            } else {
                selected = nil
            }
            guard let selected, !selected.surface.isEmpty else {
                throw Unavailable(message: "The refined selection holds no pixels of “\(layer.name)”.")
            }
            return Layer(name: document.nextLayerName(), content: .pixels(selected))
        }

        copy = EditorSession.reidentified(copy)
        copy.name = layer.name + " copy"
        if colorAmount == 0, document.exact16BitEditingUnavailableReason == nil { copy.convertRasters(to: document.pixelFormat) }
        copy.mask = mask(selection, format: document.pixelFormat, layer: copy)
        return copy
    }

    private static func mask(_ selection: Selection, format: PixelFormat, layer: Layer) -> LayerMask {
        var mask = LayerMask(size: .zero, fill: 0)
        mask.buffer = selection.mask
        if format == .rgba16u || layer.raster?.surface.format == .rgba16u { mask.promoteTo16Bit() }
        return mask
    }
}
