// File ▸ Export ▸ Export Slices…: writes each user slice of the flattened image as its own image in a
// chosen folder, named `<document>-<slice name or number>`. The files go through the ordinary export path
// (`DocumentActions.exportDocument`) on a cropped copy, so mode gates and encoders are the same as Export As.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import UniformTypeIdentifiers

enum SliceExport {
    /// The formats Export Slices writes.
    nonisolated static let formats: [ExportFormat] = [.png, .jpeg, .tiff, .avif]

    /// Why Export Slices can't run, or nil.
    static func unavailableReason(colorMode: ColorMode, slices: [Slice]) -> String? {
        if let reason = ExportFormat.png.unavailableReason(in: colorMode) { return reason }
        if slices.isEmpty { return "Draw slices with the Slice tool first." }
        return nil
    }

    static func unavailableReason(in document: Document) -> String? {
        unavailableReason(colorMode: document.colorMode, slices: document.slices)
    }

    /// Each slice (in number order) and the file it is written to. Names are made safe for the file system and
    /// unique within the export.
    nonisolated static func destinations(_ slices: [Slice], baseName: String, format: ExportFormat,
                                         in folder: URL) -> [(slice: Slice, url: URL)] {
        let numbers = Slice.numbers(slices)
        var used: Set<String> = []
        return Slice.ordered(slices).map { slice in
            let number = numbers[slice.id] ?? 0
            let part = slice.name ?? Slice.defaultName(number)
            return (slice, destination(baseName: baseName, part: part, fallback: Slice.defaultName(number),
                                       format: format, in: folder, used: &used))
        }
    }

    /// Sanitizes names and resolves case-insensitive collisions for slice and artboard batches.
    nonisolated static func destination(baseName: String, part: String, fallback: String, format: ExportFormat,
                                        in folder: URL, used: inout Set<String>) -> URL {
        func key(_ name: String) -> String {
            name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        var stem = safe("\(baseName)-\(part)")
        if used.contains(key(stem)) { stem = safe("\(baseName)-\(part)-\(fallback)") }
        var extra = 2
        let base = stem
        while !used.insert(key(stem)).inserted {
            stem = "\(base)-\(extra)"
            extra += 1
        }
        return folder.appendingPathComponent(stem).appendingPathExtension(format.fileExtension)
    }

    nonisolated private static func safe(_ name: String) -> String {
        let separators = CharacterSet(charactersIn: "/:\\\0").union(.newlines)
        let cleaned = name.map { $0.unicodeScalars.contains(where: separators.contains) ? "-" : $0 }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix(".") ? "_" + trimmed : trimmed
    }

    /// Writes every slice of `document` (a settled snapshot) and returns the files. Runs on a worker.
    nonisolated static func write(_ document: Document, baseName: String, format: ExportFormat,
                                  options: ExportOptions = ExportOptions(), to folder: URL) throws -> [URL] {
        let exact = document.exact16BitEditingUnavailableReason != nil
        if let reason = format.unavailableReason(in: document.colorMode)
            ?? ExportFormat.png.unavailableReason(in: document.colorMode) {
            throw IOError.unsupportedFormat(reason)
        }
        guard formats.contains(format) else { throw IOError.unsupportedFormat("\(format.displayName) slice export") }
        var options = options
        if exact { options.sixteenBit = true }
        // A refused crop returns the original canvas. Check the entire batch before replacing any file.
        for slice in document.slices {
            if let reason = ImageOps.cropSizeRefusal(slice.rect.size) { throw IOError.writeFailed(reason) }
        }
        try format.validateSliceSizes(in: document, options: options)
        let deep = try LayerTreeStack.needsWorker(document)
        let outputs = destinations(document.slices, baseName: baseName, format: format, in: folder)
        return try DocumentIO.withFixedDestinations(outputs.map(\.url)) {
            try outputs.map { slice, url in
                try Task.checkCancellation()
                if exact {
                    let region = slice.rect.intersection(document.bounds)
                    let source = try Compositor.exportExactRegion(region, in: document)
                    try DocumentIO.exportExact16Composite(source, document: document, format: format, options: options, to: url)
                    return url
                }
                var cropped = try LayerTreeStack.run(ifNeeded: deep) {
                    ImageOps.crop(document, to: slice.rect, deletePixels: false)
                }
                cropped.colorSamplers = []
                cropped.slices = []
                try DocumentActions.exportDocument(cropped, format: format, options: options, to: url)
                return url
            }
        }
    }

    /// Asks for a folder and a format, then exports on a worker. Existing files are replaced only after asking.
    enum Batch: Sendable {
        case slices, artboards

        var formats: [ExportFormat] { self == .slices ? SliceExport.formats : ArtboardExport.formats }

        var singular: String { self == .slices ? "slice" : "artboard" }
        var plural: String { singular + "s" }

        func unavailableReason(in document: Document) -> String? {
            switch self {
            case .slices: SliceExport.unavailableReason(in: document)
            case .artboards: ArtboardExport.unavailableReason(in: document)
            }
        }

        func targets(_ document: Document, baseName: String, format: ExportFormat, in folder: URL) -> [URL] {
            switch self {
            case .slices: SliceExport.destinations(document.slices, baseName: baseName, format: format, in: folder).map(\.url)
            case .artboards: ArtboardExport.destinations(document, baseName: baseName, format: format, in: folder).map(\.url)
            }
        }

        nonisolated func write(_ document: Document, baseName: String, format: ExportFormat, options: ExportOptions = ExportOptions(),
                               to folder: URL) throws -> [URL] {
            switch self {
            case .slices: try SliceExport.write(document, baseName: baseName, format: format, options: options, to: folder)
            case .artboards: try ArtboardExport.write(document, baseName: baseName, format: format, options: options, to: folder)
            }
        }
    }

    static func run(_ s: EditorSession, batch: Batch = .slices) {
        s.endPendingToolEdits()
        if let reason = batch.unavailableReason(in: s.committedDocument) {
            s.showMessage(reason)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Choose a folder for the \(batch.plural)."
        let formats = batch.formats.filter { $0.unavailableReason(in: s.committedDocument.colorMode) == nil }
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: formats.map(\.displayName))
        let label = NSTextField(labelWithString: "Format:")
        let accessory = NSStackView(views: [label, popup])
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        let baseName = (s.displayName as NSString).deletingPathExtension
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let folder = panel.url?.resolvingSymlinksInPath() else { return }
            guard formats.indices.contains(popup.indexOfSelectedItem) else { return }
            let format = formats[popup.indexOfSelectedItem]
            s.endPendingToolEdits()
            let document = s.committedDocument
            if let reason = batch.unavailableReason(in: document) {
                s.showMessage(reason)
                return
            }
            let targets = batch.targets(document, baseName: baseName, format: format, in: folder)
            // The answer below covers what is there now.
            let files = targets.map(FileRecord.init)
            let item = targets.count == 1 ? batch.singular : batch.plural
            let existing = targets.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !existing.isEmpty {
                let alert = NSAlert()
                alert.messageText = existing.count == 1 ? "Replace “\(existing[0].lastPathComponent)”?"
                                                        : "Replace \(existing.count) existing files?"
                alert.informativeText = "Files with the same names already exist in “\(folder.lastPathComponent)”."
                alert.addButton(withTitle: "Replace")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            var exportOptions = ExportOptions()
            exportOptions.tiffCompression = s.app.preferences.tiffCompression
            s.app.preferences.share(in: &exportOptions)
            let options = exportOptions
            s.showMessage("Exporting \(targets.count) \(item)…")
            let export = DocumentActions.export(from: s, to: targets, replacing: files, format: format) {
                try batch.write(document, baseName: baseName, format: format, options: options, to: folder)
            }
            Task {
                switch await export.value {
                case .success(let urls):
                    s.showMessage("Exported \(urls.count) \(item) to “\(folder.lastPathComponent)”")
                case .failure(is DocumentActions.WriteCancelled): s.showMessage("Not every \(batch.singular) was exported")
                case .failure(let error):
                    let title = "Couldn't export the \(batch.plural)"
                    s.showMessage(title)
                    ShellAlerts.show(error, title: title, in: SessionWindows.shared.window(for: s))
                }
            }
        }
        if let w = SessionWindows.shared.window(for: s) { panel.beginSheetModal(for: w, completionHandler: finish) } else { finish(panel.runModal()) }
    }
}
