// The Paths panel's commands: why each can't run (footer, panel menu and dialogs show the reason), the
// footer's one-click versions of the path commands, and reordering. The path operations themselves
// (`savePath`, `fillPath`, `makeSelection(fromPath:…)` and the rest) belong to the path model's session file.
import ChromaCore
import ChromaTools
import Foundation

/// The Paths panel's dialogs (panel menu, ⌥-click on a footer button).
public enum PathDialogKind: String, Hashable, Sendable {
    case makeSelection, makeWorkPath, fill, stroke
}

/// Why a Paths-panel command can't run (nil: it can).
struct PathAvailability {
    let summary: PathsSummary
    let paint: PathOps.PaintAvailability
    let selectionReason: String?
    let newSelectionReason: String?
    /// Why the active layer can't take the path as its vector mask.
    let vectorMask: String?
    /// Why the active layer's vector mask can't be deleted.
    let vectorMaskEdit: String?

    /// Tools Stroke Path offers, in menu order: those the engine can stroke with (`PathOps.strokeTools`).
    static let strokeTools: [ToolID] = [.pencil, .brush, .eraser, .backgroundEraser, .cloneStamp, .patternStamp, .smudge,
                                        .blur, .sharpen, .dodge, .burn, .sponge, .colorReplacement, .mixerBrush, .spotHealing]
        .filter { $0.isBuilt && PathOps.strokeTools.contains($0) }

    var needsPath: String? {
        guard summary.activeID != nil else { return "Select a path in the Paths panel first." }
        return summary.activeHasAnchors ? nil : "“\(summary.activeName ?? "Path")” has no anchor points."
    }

    var fill: String? { needsPath ?? paint.fill }

    func stroke(with tool: ToolID) -> String? {
        needsPath ?? paint.stroke(with: tool)
    }

    /// Stroke Path… before a tool is chosen.
    var strokeDialog: String? { stroke(with: .brush) }

    var makeSelection: String? { needsPath ?? newSelectionReason }
    var makeWorkPath: String? { selectionReason.map { _ in "Make a selection to turn into a work path." } }
    var delete: String? {
        if summary.activeIsVectorMask { return vectorMaskEdit }
        return summary.activeID == nil ? "Select a path to delete." : nil
    }
    var rename: String? {
        if summary.activeIsVectorMask { return PathRow.vectorMaskNameReason }
        return summary.activeID == nil ? "Select a path to rename." : nil
    }

    var duplicate: String? {
        guard summary.activeID != nil else { return "Select a path to duplicate." }
        return summary.activeIsWorkPath ? "Save the Work Path before duplicating it." : nil
    }
}

extension EditorSession {
    /// Reads the observed path summary, paint target facts and selection availability.
    var pathAvailability: PathAvailability {
        PathAvailability(summary: pathRows.summary, paint: pathPaintAvailability, selectionReason: availability.needsSelection,
                         newSelectionReason: availability.makeSelection,
                         vectorMask: menuFacts.vectorMask.addFromPathReason, vectorMaskEdit: menuFacts.vectorMask.editReason)
    }

    /// The tool the footer's Stroke button uses: the active tool when Stroke Path offers it, else the Brush.
    var pathStrokeTool: ToolID {
        PathAvailability.strokeTools.contains(activeToolID) ? activeToolID : .brush
    }

    /// Runs a path command after pending tool edits, or shows why it can't run.
    private func runPathCommand(_ reason: (PathAvailability) -> String?, _ body: () -> Void) {
        endPendingToolEdits()
        if let problem = reason(pathAvailability) { showMessage(problem); return }
        body()
    }

    var makePathShapeReason: String? {
        let state = snapshot
        return pathRows.summary.makeShape.reason(mode: state.colorMode, depth: state.bitDepth,
                                                 options: options.vector, foreground: app.foregroundColor)
    }

    /// Why the Pen tools can't draw shapes here (nil: they can).
    var penShapeReason: String? {
        PathOps.ShapeAvailability.modeReason(mode: menuFacts.colorMode, depth: menuFacts.bitDepth)
    }

    /// Chooses what the Pen tools draw. A contour being drawn ends as it does when the tool changes.
    func setPenOutput(_ output: PenOutput) {
        guard output != options.vector.penOutput else { return }
        if output == .shape, let reason = penShapeReason { showMessage(reason); return }
        endPendingToolEdits()
        activeTool.deactivate(self)
        options.vector.penOutput = output
        invalidateOverlay()
    }

    func makeShapeFromActivePath() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = makePathShapeReason { showMessage(reason); return }
        PathOps.makeShape(in: self)
    }

    // MARK: Path Selection's contours

    /// How the selected contours combine with those before them. Nil when they differ or none is selected.
    var contourOperation: PathOperation? { PathTools.operation(in: snapshot, selected: selectedContours) }
    var contourOperationReason: String? { PathTools.operationReason(in: snapshot, selected: selectedContours) }
    func contourOperationHelp(_ operation: PathOperation) -> String {
        PathTools.help(for: operation, in: snapshot, selected: selectedContours)
    }

    func setContourOperation(_ operation: PathOperation) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = contourOperationReason { showMessage(reason); return }
        PathTools.setOperation(operation, in: self)
    }

    /// Why Merge can't run (nil: it can). The answer is kept until the contours change.
    var mergeContoursReason: String? {
        _ = structureRevision
        return PathTools.mergeReason(in: self)
    }

    func mergeContours() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = mergeContoursReason { showMessage(reason); return }
        PathTools.mergeContours(in: self)
    }

    /// Footer: Fill path with foreground color.
    func fillActivePathWithForeground() {
        runPathCommand(\.fill) { fillPath(color: document.grayCodeFromInterface(app.foregroundColor), opacity: 1, blendMode: .normal) }
    }

    /// Footer: Stroke path with brush.
    func strokeActivePath(with tool: ToolID? = nil, simulatePressure: Bool = false) {
        let tool = tool ?? pathStrokeTool
        runPathCommand({ $0.stroke(with: tool) }) { strokePath(with: tool, simulatePressure: simulatePressure) }
    }

    /// Footer and ⌘-click on a row: Load path as a selection. Shift adds, Option subtracts, both intersect.
    func loadActivePathAsSelection(mode: SelectionMode = .replace, feather: Double = 0, antiAlias: Bool = true) {
        runPathCommand(\.makeSelection) {
            guard let id = pathRows.summary.activeID else { return }
            makeSelection(fromPath: id, feather: feather, antiAlias: antiAlias, mode: document.selection == nil ? .replace : mode)
        }
    }

    /// Footer: Make work path from selection, at the default tolerance.
    func makeWorkPathFromSelection(tolerance: Double = 2) {
        runPathCommand(\.makeWorkPath) { makeWorkPath(tolerance: tolerance) }
    }

    func deleteActivePath() {
        runPathCommand(\.delete) { if let id = pathRows.summary.activeID { deletePath(id) } }
    }

    func duplicateActivePath() {
        runPathCommand(\.duplicate) { if let id = pathRows.summary.activeID { duplicatePath(id) } }
    }

    /// Opens a path dialog, or shows why its command can't run.
    func openPathDialog(_ kind: PathDialogKind) {
        endPendingToolEdits()
        let a = pathAvailability
        let problem: String? = switch kind {
        case .makeSelection: a.makeSelection
        case .makeWorkPath: a.makeWorkPath
        case .fill: a.fill
        case .stroke: a.strokeDialog
        }
        if let problem { showMessage(problem); return }
        activeDialog = .path(kind)
    }

    /// Moves saved path `id` to `index` in the panel's order (drag to reorder). The Work Path and the vector mask stay after them.
    func movePath(_ id: UUID, to index: Int) {
        endPendingToolEdits()
        guard let from = document.paths.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(index, 0), document.paths.count - 1)
        guard from != to else { return }
        perform("Reorder Paths") { d in
            guard let i = d.paths.firstIndex(where: { $0.id == id }) else { return }
            let path = d.paths.remove(at: i)
            d.paths.insert(path, at: min(to, d.paths.count))
        }
    }

    /// The name Save Path suggests for the Work Path ("Path 1", "Path 2", …).
    var suggestedSavedPathName: String {
        let used = document.paths.compactMap { p -> Int? in
            guard p.name.hasPrefix("Path ") else { return nil }
            return Int(p.name.dropFirst(5))
        }
        return "Path \((used.max() ?? 0) + 1)"
    }
}
