// The layer-bounds outline the canvas shows on hover: what a Move click would select (Show Layer Bounds on
// Hover), or the layer under the pointer in the Layers panel (Show Hover Bounds from Layers).
//
// Performance: `update` runs on every pointer move. It returns at once when nothing it depends on changed (the
// document pixel under the pointer, the document revision, the Layer/Group choice and the settings), and
// otherwise hit-tests one pixel per layer top-down (`MoveTargeting`). A target's bounds are scanned off the main
// thread the first time it is hovered in a document revision and cached for that revision; the outline appears
// when they arrive. The overlay redraws only when the outline changes.
import ChromaCore
import ChromaTools
import CoreGraphics

@MainActor
final class CanvasHoverBounds {
    /// What the outline depends on; an unchanged key means an unchanged outline.
    private struct Key: Equatable {
        var pixel: IntPoint?
        var documentRevision: UInt64
        var autoSelect: AutoSelectTarget
        var layersPanelLayer: LayerID?
        var showsHover: Bool
        var showsLayersPanel: Bool
    }

    /// The row the pointer is over in the Layers panel, set by the list.
    var layersPanelLayer: LayerID?
    /// Called when bounds computed in the background change `rect`.
    var onChange: (() -> Void)?
    /// The outlined layer or group, and its document-space bounds (nil while they are being computed).
    private(set) var target: LayerID?
    private(set) var rect: CGRect?
    private var key: Key?
    /// Bounds computed for `boundsRevision`, and scans still running for it.
    private var boundsCache: [LayerID: CGRect?] = [:]
    private var scans: [LayerID: Task<Void, Never>] = [:]
    private var boundsRevision: UInt64?

    /// Recomputes the outline. `pointer` is the canvas pointer in document space (nil off the canvas);
    /// `canvasHover` is false during a drag, pan, guide drag or pending transform, or with another tool.
    /// Returns true when `rect` changed.
    @discardableResult
    func update(_ session: EditorSession, pointer: CGPoint?, canvasHover: Bool) -> Bool {
        guard canvasHover || layersPanelLayer != nil else { return clear() }
        let prefs = MovePreferences.shared
        let selection = session.options.selection
        let panel = prefs.showsLayersPanelHoverBounds ? layersPanelLayer : nil
        let hovering = panel == nil && canvasHover && prefs.showsHoverBounds && selection.autoSelectLayer && pointer != nil
        guard panel != nil || hovering else { return clear() }
        let pixel = hovering ? pointer.map { IntPoint(x: Int($0.x.rounded(.down)), y: Int($0.y.rounded(.down))) } : nil
        let revision = session.documentRevision
        let next = Key(pixel: pixel, documentRevision: revision, autoSelect: selection.autoSelectTarget,
                       layersPanelLayer: panel, showsHover: hovering, showsLayersPanel: panel != nil)
        if next == key { return false }
        key = next
        let doc = session.document
        if let panel {
            target = doc.layer(panel) == nil ? nil : panel
        } else if let pixel {
            target = MoveTargeting.autoSelectTarget(in: doc, at: pixel, options: selection)?.id
        } else {
            target = nil
        }
        guard let target else { return assign(nil) }
        return assign(bounds(of: target, in: doc, revision: revision))
    }

    /// Hides the outline (the pointer left the canvas, the tool changed or a gesture began).
    @discardableResult
    func clear() -> Bool {
        key = nil
        target = nil
        return assign(nil)
    }

    /// Waits for running bounds scans (tests and benchmarks).
    func settle() async {
        while let scan = scans.values.first { await scan.value }
    }

    private func assign(_ r: CGRect?) -> Bool {
        guard r != rect else { return false }
        rect = r
        return true
    }

    /// Cached bounds, or nil after starting a background scan whose result arrives through `onChange`.
    private func bounds(of id: LayerID, in doc: Document, revision: UInt64) -> CGRect? {
        if boundsRevision != revision {
            boundsRevision = revision
            boundsCache.removeAll(keepingCapacity: true)
            for scan in scans.values { scan.cancel() }
            scans.removeAll()
        }
        if let cached = boundsCache[id] { return cached }
        guard scans[id] == nil, let layer = doc.layer(id) else { return nil }
        let canvas = doc.bounds
        scans[id] = Task { [weak self] in
            let r = await Task.detached(priority: .userInitiated) {
                MoveTargeting.contentBounds(of: layer, documentBounds: canvas)
            }.value
            guard let self, !Task.isCancelled, boundsRevision == revision else { return }
            scans[id] = nil
            boundsCache[id] = r
            if target == id, assign(r) { onChange?() }
        }
        return nil
    }
}
