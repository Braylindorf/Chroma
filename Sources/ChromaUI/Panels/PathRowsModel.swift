// What the Paths panel shows, kept outside `EditorSession.document`'s (unobserved) churn.
//
// `EditorSession` calls `update(from:)` after every structural change (commits, undo/redo, focus changes). It
// returns at once when the paths, the active layer's vector mask, the active path and the canvas size are unchanged (array
// identity makes that O(1) for untouched paths), so a brush stroke costs the panel one comparison. SwiftUI reads `summary`, which is
// written only when it differs; the AppKit list takes row changes from `addListener`.
import ChromaCore
import ChromaTools
import Foundation
import Observation

/// One row of the Paths panel: a saved path, the Work Path or the active layer's vector mask.
struct PathRow: Equatable, Identifiable {
    static let vectorMaskNameReason = "The vector mask is named after its layer. Rename the layer instead."

    var path: VectorPath
    var isWorkPath = false
    var isVectorMask = false
    /// Saved paths can be renamed and reordered.
    var isSaved: Bool { !isWorkPath && !isVectorMask }
    var id: UUID { path.id }
    var name: String { path.name }
}

/// What the footer, the panel menu and the path dialogs enable.
struct PathsSummary: Equatable {
    var activeID: UUID?
    var activeName: String?
    var activeIsWorkPath = false
    var activeIsVectorMask = false
    var activeHasAnchors = false
    var makeShape = PathOps.ShapeAvailability(path: nil)
    var hasWorkPath = false
    var savedCount = 0
}

/// What changed in one update, for the AppKit list.
struct PathRowsChange {
    /// Rows were added, removed or reordered.
    var orderChanged = false
    /// Rows whose content or name changed (their thumbnails redraw).
    var changed: Set<UUID> = []
    var activeChanged = false
    var canvasChanged = false
}

@Observable
@MainActor
final class PathRowsModel {
    private(set) var summary = PathsSummary()
    /// Saved paths in panel order, then the Work Path, then the active layer's vector mask.
    @ObservationIgnored private(set) var rows: [PathRow] = []
    @ObservationIgnored private(set) var activeID: UUID?
    @ObservationIgnored private(set) var canvas = IntSize(width: 1, height: 1)
    @ObservationIgnored private var lastWork: VectorPath?
    @ObservationIgnored private var lastPaths: [VectorPath] = []
    @ObservationIgnored private var lastMask: VectorPath?
    @ObservationIgnored private var listeners: [Int: (PathRowsChange) -> Void] = [:]
    @ObservationIgnored private var nextListener = 0

    func addListener(_ body: @escaping (PathRowsChange) -> Void) -> Int {
        nextListener += 1
        listeners[nextListener] = body
        return nextListener
    }

    func removeListener(_ token: Int) { listeners[token] = nil }

    func row(_ id: UUID) -> PathRow? { rows.first { $0.id == id } }

    /// Why a row can't be renamed (nil: it can, or there is none).
    func renameReason(_ id: UUID) -> String? { row(id)?.isVectorMask == true ? PathRow.vectorMaskNameReason : nil }

    func update(from doc: Document) {
        let active = doc.shownPathID, mask = doc.vectorMaskPath
        let pathsChanged = doc.workPath != lastWork || doc.paths != lastPaths || mask != lastMask
        guard pathsChanged || active != activeID || doc.size != canvas else { return }
        var change = PathRowsChange()
        change.canvasChanged = doc.size != canvas
        change.activeChanged = active != activeID
        if pathsChanged {
            var next = doc.paths.map { PathRow(path: $0) }
            if let work = doc.workPath { next.append(PathRow(path: work, isWorkPath: true)) }
            if let mask { next.append(PathRow(path: mask, isVectorMask: true)) }
            change.orderChanged = next.map(\.id) != rows.map(\.id)
            let old = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for r in next where old[r.id] != r { change.changed.insert(r.id) }
            rows = next
            lastWork = doc.workPath
            lastPaths = doc.paths
            lastMask = mask
        }
        activeID = active
        canvas = doc.size
        let current = active.flatMap(row)
        let s = PathsSummary(activeID: current?.id, activeName: current?.name, activeIsWorkPath: current?.isWorkPath ?? false,
                             activeIsVectorMask: current?.isVectorMask ?? false,
                             activeHasAnchors: current.map { !$0.path.isEmpty } ?? false,
                             makeShape: PathOps.ShapeAvailability(path: current?.path, canvas: doc.bounds), hasWorkPath: doc.workPath != nil, savedCount: doc.paths.count)
        if s != summary { summary = s }
        for l in listeners.values { l(change) }
    }
}
