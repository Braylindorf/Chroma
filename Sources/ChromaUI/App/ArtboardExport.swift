import ChromaCore
import ChromaIO
import ChromaRender
import Foundation

enum ArtboardExport {
    nonisolated static let formats: [ExportFormat] = [.png, .jpeg, .avif]

    nonisolated private static func exportable(_ layer: Layer, in canvas: IntRect) -> Bool {
        layer.isVisible && layer.artboard?.rect.intersects(canvas) == true
    }

    nonisolated static func unavailableReason(in document: Document) -> String? {
        if document.colorMode == .cmyk { return "Artboards require an RGB-backed document." }
        return document.layers.contains { exportable($0, in: document.bounds) } ? nil : "Create a visible artboard first."
    }

    nonisolated static func destinations(_ document: Document, baseName: String, format: ExportFormat,
                                         in folder: URL) -> [(id: LayerID, url: URL)] {
        var used: Set<String> = []
        let visibleBoards = document.layers.reversed().filter { exportable($0, in: document.bounds) }
        return visibleBoards.enumerated().map { index, layer in
            let fallback = "Artboard \(index + 1)"
            let name = layer.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = SliceExport.destination(baseName: baseName, part: name.isEmpty ? fallback : name,
                                              fallback: fallback, format: format, in: folder, used: &used)
            return (layer.id, url)
        }
    }

    nonisolated static func write(_ document: Document, baseName: String, format: ExportFormat,
                                  options: ExportOptions = ExportOptions(), to folder: URL) throws -> [URL] {
        guard formats.contains(format) else { throw IOError.unsupportedFormat("\(format.displayName) artboard export") }
        if let reason = unavailableReason(in: document) ?? format.unavailableReason(in: document.colorMode) {
            throw IOError.unsupportedFormat(reason)
        }
        let exact = document.exact16BitEditingUnavailableReason != nil
        var options = options
        if exact { options.sixteenBit = true }
        // Match the region used by Compositor.exportArtboard, including partially visible boards.
        let sizes = document.layers.compactMap { layer -> IntSize? in
            guard exportable(layer, in: document.bounds) else { return nil }
            return layer.artboard?.rect.intersection(document.bounds).size
        }
        try format.validateBatchSizes(sizes, in: document, options: options)
        let outputs = destinations(document, baseName: baseName, format: format, in: folder)
        return try DocumentIO.withFixedDestinations(outputs.map(\.url)) {
            try outputs.map { id, url in
                try Task.checkCancellation()
                let composite = try Compositor.exportArtboard(id, in: document)
                if exact {
                    try DocumentIO.exportExact16Composite(composite, document: document, format: format, options: options, to: url)
                } else {
                    try DocumentIO.export(document: document, composite: composite, format: format, options: options, to: url)
                }
                return url
            }
        }
    }
}
