import ChromaCore
import ChromaTools
import Foundation

public extension EditorSession {
    /// Saves the Work Path under a persistent name and selects it.
    func savePath(name: String) {
        preparePathCommand()
        guard var path = document.workPath else { return }
        path.name = pathName(name)
        perform("Save Path") { doc in
            doc.workPath = nil
            doc.paths.append(path)
            doc.activePathID = path.id
        }
    }

    /// Shows a Work Path, a saved path or the active layer's vector mask (by the layer's ID), or hides the path overlay
    /// when passed nil. This isn't a history step.
    func selectPath(_ id: UUID?) {
        guard id != document.shownPathID, id.map({ document.listedPath($0) != nil }) ?? true else { return }
        endPreviewIfNeeded()
        modifyWithoutHistory { $0.showPath(id) }
        invalidateOverlay()
    }

    /// Renames a saved path.
    func renamePath(_ id: UUID, to name: String) {
        preparePathCommand()
        if let reason = pathRows.renameReason(id) { showMessage(reason); return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = document.paths.firstIndex(where: { $0.id == id }),
              document.paths[index].name != trimmed else { return }
        perform("Rename Path") { $0.paths[index].name = trimmed }
    }

    /// Deletes a saved path, the Work Path or the active layer's vector mask.
    func deletePath(_ id: UUID) {
        PathTools.discardTransform(ofPath: id, in: self)
        preparePathCommand()
        if let layer = document.activeLayerID, id == document.vectorMaskPath?.id { deleteVectorMask(layer); return }
        guard document.path(id) != nil else { return }
        perform("Delete Path") { doc in
            doc.paths.removeAll { $0.id == id }
            if doc.workPath?.id == id { doc.workPath = nil }
            if doc.activePathID == id { doc.activePathID = nil }
        }
    }

    /// Makes an independent saved copy and selects it.
    func duplicatePath(_ id: UUID) {
        preparePathCommand()
        guard var copy = document.listedPath(id) else { return }
        copy.id = UUID()
        let root = copy.name + " copy"
        var name = root
        var suffix = 2
        let names = Set(document.paths.map(\.name))
        while names.contains(name) { name = "\(root) \(suffix)"; suffix += 1 }
        copy.name = name
        perform("Duplicate Path") { doc in
            doc.paths.append(copy)
            doc.activePathID = copy.id
        }
    }

    /// Creates and selects an empty saved path.
    func newPath() {
        preparePathCommand()
        let path = VectorPath(name: pathName(""))
        perform("New Path") { doc in
            doc.paths.append(path)
            doc.activePathID = path.id
        }
    }

    /// Builds a pixel selection from the identified path, defaulting to the active path.
    func makeSelection(fromPath id: UUID? = nil, feather: Double = 0, antiAlias: Bool = true,
                       mode: SelectionMode = .replace) {
        preparePathCommand()
        guard let path = id.map({ document.listedPath($0) }) ?? document.activePath else {
            showMessage("Select a path first.")
            return
        }
        applyPathSelection(path, feather: feather, antiAlias: antiAlias, mode: mode)
    }

    /// Builds a pixel selection from the supplied path geometry.
    func makeSelection(fromPath path: VectorPath, feather: Double = 0, antiAlias: Bool = true,
                       mode: SelectionMode = .replace) {
        preparePathCommand()
        applyPathSelection(path, feather: feather, antiAlias: antiAlias, mode: mode)
    }

    private func applyPathSelection(_ path: VectorPath, feather: Double, antiAlias: Bool, mode: SelectionMode) {
        guard !path.isEmpty else { showMessage("Draw a path first."); return }
        guard allowsNewSelection() else { return }
        let result = PathOps.selection(from: path, canvas: document.size, feather: feather, antiAlias: antiAlias,
                                       combining: document.selection, mode: mode)
        if result?.mask != document.selection?.mask { perform("Make Selection") { $0.selection = result } }
    }

    /// Replaces the current pixel selection with its traced Work Path.
    func makeWorkPath(tolerance: Double = 2) {
        preparePathCommand()
        guard let selection = document.selection else { showMessage("Make a selection first."); return }
        let path = PathOps.path(from: selection, tolerance: tolerance)
        guard !path.isEmpty else { showMessage("The selection has no edge to trace."); return }
        perform("Make Work Path") { doc in
            doc.editPath(path)
            doc.selection = nil
        }
    }

    /// Fills the active path into the active pixel layer.
    func fillPath(color: RGBA, opacity: Double = 1, blendMode: BlendMode = .normal,
                  feather: Double = 0, antiAlias: Bool = true, preserveTransparency: Bool = false) {
        preparePathCommand()
        guard let path = document.activePath, !path.isEmpty else { showMessage("Draw a path first."); return }
        if let reason = pathAvailability.paint.fill(preserveTransparency: preserveTransparency) {
            showMessage(reason)
            return
        }
        PathOps.fill(path, in: self, color: color, opacity: opacity, blendMode: blendMode,
                     feather: feather, antiAlias: antiAlias, preserveTransparency: preserveTransparency)
    }

    /// Strokes the active path with the chosen brush and its current settings.
    func strokePath(with tool: ToolID, simulatePressure: Bool = false) {
        preparePathCommand()
        guard let path = document.activePath, !path.isEmpty else { showMessage("Draw a path first."); return }
        if let reason = pathAvailability.paint.stroke(with: tool) { showMessage(reason); return }
        if simulatePressure, let reason = PathOps.pressureUnavailableReason(for: tool, options: options.paint) {
            showMessage(reason)
            return
        }
        PathOps.stroke(path, in: self, with: tool, simulatePressure: simulatePressure)
    }

    private func preparePathCommand() {
        endPreviewIfNeeded()
        endPendingToolEdits()
    }

    private func pathName(_ proposed: String) -> String {
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let names = Set(document.paths.map(\.name))
        var suffix = 1
        while names.contains("Path \(suffix)") { suffix += 1 }
        return "Path \(suffix)"
    }
}
