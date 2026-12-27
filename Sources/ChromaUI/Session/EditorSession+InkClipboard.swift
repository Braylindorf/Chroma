import AppKit
import ChromaCore
import ChromaIO
import ChromaTools

extension EditorSession {
    nonisolated static let inkClipboardType = NSPasteboard.PasteboardType("com.bsuite.chroma.cmyk-image")

    func copyInks(merged: Bool, cut: Bool, to pasteboard: NSPasteboard) {
        let reason = merged ? availability.copyMergedPixels : (cut ? availability.cutPixels : availability.copyPixels)
        if let reason { showMessage(reason); return }
        let name = pasteboard.name, revision = pasteboard.changeCount
        let settings = app.colorSettings.conversion
        let maskTarget = paintTarget == .mask
        prepareImageEdit(cut ? "Cut" : merged ? "Copy Merged" : "Copy", prepare: { source -> InkClipboardWrite? in
            guard let (raster, area) = try source.copyingInks(merged: merged, removing: cut, maskTarget: maskTarget),
                  let profile = source.cmykProfile else { return nil }
            var normalized = raster
            normalized.offset = normalized.offset - area.origin
            var image = Document(size: area.size, inkFormat: raster.format, profile: profile)
            if let id = image.activeLayerID { image.updateLayer(id) { $0.content = .inks(normalized) } }
            let plates = try DocumentIO.encodeInkClipboard(image)
            let proof = try DocumentIO.encodeInkClipboardProof(image, settings: settings)
            var afterCut: Document?
            if cut {
                var result = source
                if try result.removeClipboardInks(from: source.activeLayerID, selection: source.selection,
                                                  maskTarget: maskTarget, canvasOnly: false) { afterCut = result }
            }
            return InkClipboardWrite(plates: plates, proof: proof, afterCut: afterCut)
        }, publish: { session, prepared in
            guard let prepared else { return }
            let board = NSPasteboard(name: name)
            guard board.changeCount == revision else {
                throw IOError.writeFailed("the clipboard changed while copying the image")
            }
            let item = NSPasteboardItem()
            guard item.setData(prepared.plates, forType: Self.inkClipboardType),
                  item.setData(prepared.proof, forType: .png) else {
                throw IOError.writeFailed("could not prepare the CMYK clipboard image")
            }
            board.clearContents()
            defer { if name == .general { session.app.imageClipboardRevision &+= 1 } }
            guard board.writeObjects([item]) else {
                throw IOError.writeFailed("could not publish the CMYK clipboard image")
            }
            if let afterCut = prepared.afterCut {
                session.performImmediately("Cut", constrainingEdits: false) { $0 = afterCut }
            }
        })
    }

    func layerViaInks(cut: Bool) {
        if let reason = cut ? availability.cutPixels : availability.copyPixels { showMessage(reason); return }
        let maskTarget = paintTarget == .mask
        let action = cut ? "Layer Via Cut" : "Layer Via Copy"
        prepareImageEdit(action, prepare: { source -> Document? in
            guard let id = source.activeLayerID,
                  let (raster, _) = try source.copyingInks(merged: false, removing: cut, maskTarget: maskTarget) else { return nil }
            var result = source
            if cut { _ = try result.removeClipboardInks(from: id, selection: source.selection, maskTarget: maskTarget, canvasOnly: false) }
            let layer = Layer(name: result.nextLayerName(), content: .inks(raster))
            result.insert(layer, above: id)
            result.setActiveLayer(layer.id)
            return result
        }, publish: { session, result in
            guard let result else { return }
            session.performImmediately(action, constrainingEdits: false) { $0 = result }
        })
    }

    func clearInks(destination: CanvasGestureInput? = nil) {
        if isConvertingMode { showMessage("A conversion is running."); return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let destination, !destination.isValid(in: document) { return }
        let id = destination.map { $0.layer } ?? document.activeLayerID
        let selection = destination.map { $0.selection } ?? document.selection
        let maskTarget = destination.map { $0.target == .mask } ?? (paintTarget == .mask)
        do {
            var result = document
            if try result.removeClipboardInks(from: id, selection: selection, maskTarget: maskTarget, canvasOnly: true) {
                performImmediately("Clear", constrainingEdits: false) { $0 = result }
            }
        } catch {
            showMessage(error.localizedDescription)
        }
    }
}

private struct InkClipboardWrite: Sendable {
    let plates: Data
    let proof: Data
    let afterCut: Document?
}
