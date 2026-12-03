import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools

extension EditorSession {
    nonisolated static let exact16ClipboardType = NSPasteboard.PasteboardType("com.bsuite.chroma.exact-16-png")

    private static func exact16ClipboardMarker(mode: ColorMode, digest: String) -> String {
        "\(mode.rawValue):\(digest)"
    }

    /// UI and dispatch share the cut locking checks.
    static func exact16CopyReason(_ document: Document, cut: Bool) -> String? {
        guard let layer = document.activeLayer, layer.raster?.surface.format == .rgba16u else { return nil }
        if cut, layer.kind != .pixels || layer.locks.contains(.pixels) || layer.locks.contains(.transparency) {
            return "Choose a pixel layer with pixels and transparency unlocked."
        }
        return nil
    }

    func copyExact16(cut: Bool, to pasteboard: NSPasteboard) {
        let source = document
        if let reason = Self.exact16CopyReason(source, cut: cut) { showMessage(reason); return }
        guard let layer = source.activeLayer, let raster = layer.raster,
              let copy = PixelOps.copyExact16(raster, selection: source.selection) else { return }
        do {
            var normalized = copy.raster
            normalized.offset = normalized.offset - copy.bounds.origin
            try writeExact16Clipboard(normalized, size: copy.bounds.size, source: source, to: pasteboard)
            if cut {
                performImmediately("Cut") { doc in
                    doc.updateLayer(layer.id) { $0.withPixels { PixelOps.cutExact16(&$0, selection: source.selection) } }
                }
            }
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    func copyExact16Merged(to pasteboard: NSPasteboard) {
        let source = document
        do {
            var raster = try compositor.rasterizingExact16(source, selection: source.selection)
            let area = source.selection?.bounds?.intersection(source.bounds) ?? raster.contentBounds() ?? .zero
            guard !area.isEmpty else { return }
            raster.offset = raster.offset - area.origin
            try writeExact16Clipboard(raster, size: area.size, source: source, to: pasteboard)
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    private func writeExact16Clipboard(_ raster: RasterContent, size: IntSize, source: Document, to pasteboard: NSPasteboard) throws {
        let data = try DocumentIO.encodeExact16Clipboard(raster, size: size, mode: source.colorMode, profile: source.colorProfile)
        pasteboard.clearContents()
        defer { if pasteboard.name == .general { app.imageClipboardRevision &+= 1 } }
        guard pasteboard.setData(data, forType: .png),
              pasteboard.setString(Self.exact16ClipboardMarker(mode: source.colorMode, digest: source.colorProfile.digest),
                                   forType: Self.exact16ClipboardType) else {
            throw IOError.writeFailed("could not place the exact samples on the clipboard")
        }
    }

    func layerViaExact16(_ source: Layer, raster: RasterContent, cut: Bool) {
        if let reason = Self.exact16CopyReason(document, cut: cut) { showMessage(reason); return }
        let selection = document.selection
        guard let copy = PixelOps.copyExact16(raster, selection: selection) else { return }
        let layer = Layer(name: document.nextLayerName(), content: .pixels(copy.raster))
        performImmediately(cut ? "Layer Via Cut" : "Layer Via Copy") { doc in
            if cut { doc.updateLayer(source.id) { $0.withPixels { PixelOps.cutExact16(&$0, selection: selection) } } }
            doc.insert(layer, above: source.id)
            doc.setActiveLayer(layer.id)
        }
    }
}
