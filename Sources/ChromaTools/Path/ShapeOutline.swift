import ChromaCore
import CoreGraphics

/// A curved shape layer's outline as the path tools edit it: in document pixels, through the layer's transform.
struct ShapeOutline: Sendable {
    let layer: LayerID
    let shape: ShapeContent
    /// Its ID is the layer's.
    let path: VectorPath
    /// The stored point behind each point of `path`, so points an edit leaves alone keep their exact coordinates.
    private let stored: [CGPoint: CGPoint]

    init?(_ layer: Layer) {
        guard let shape = layer.shapeContent, case .cubicPath(let outline) = shape.kind else { return nil }
        let t = shape.transform
        guard abs(t.a * t.d - t.b * t.c) > 1e-12 else { return nil }
        self.layer = layer.id
        self.shape = shape
        let local = VectorPath(id: layer.id.raw, name: layer.name, subpaths: outline.subpaths)
        guard !t.isIdentity else { path = local; stored = [:]; return }
        path = local.applying(t)
        var points: [CGPoint: CGPoint] = [:]
        for anchor in outline.subpaths.lazy.flatMap(\.anchors) {
            for point in [anchor.point, anchor.inHandle, anchor.outHandle] { points[point.applying(t)] = point }
        }
        stored = points
    }

    /// The shape with its outline replaced, or nil when the outline can't be stored.
    func shape(drawing draft: VectorPath) -> ShapeContent? {
        var subpaths = draft.subpaths
        if !shape.transform.isIdentity {
            let inverse = shape.transform.inverted()
            func local(_ point: CGPoint) -> CGPoint { stored[point] ?? point.applying(inverse) }
            for s in subpaths.indices {
                for a in subpaths[s].anchors.indices {
                    let anchor = subpaths[s].anchors[a]
                    subpaths[s].anchors[a] = PathAnchor(local(anchor.point), in: local(anchor.inHandle),
                                                        out: local(anchor.outHandle), kind: anchor.kind)
                }
            }
        }
        guard let outline = CubicOutline(subpaths: subpaths) else { return nil }
        var result = shape
        result.kind = .cubicPath(outline)
        return result
    }
}

extension VectorPath {
    /// Whether any contour has a segment to fill or stroke.
    var hasSegments: Bool { subpaths.contains { $0.anchors.count > 1 } }

    /// Whether both are one path with the same anchors, whatever its contours' operations.
    func hasSameContours(as other: VectorPath) -> Bool {
        id == other.id && subpaths.count == other.subpaths.count
            && zip(subpaths, other.subpaths).allSatisfy { $0.isClosed == $1.isClosed && $0.anchors == $1.anchors }
    }

    /// The whole-pixel move that turns this path into `other`.
    func wholePixelMove(to other: VectorPath) -> IntPoint? {
        guard let from = subpaths.first?.anchors.first?.point, let to = other.subpaths.first?.anchors.first?.point else { return nil }
        let delta = CGPoint(x: (to.x - from.x).rounded(), y: (to.y - from.y).rounded())
        guard abs(delta.x) < 1e9, abs(delta.y) < 1e9 else { return nil }
        var moved = self
        for s in moved.subpaths.indices {
            for a in moved.subpaths[s].anchors.indices { moved.subpaths[s].anchors[a].translate(by: delta) }
        }
        return moved.subpaths == other.subpaths ? IntPoint(x: Int(delta.x), y: Int(delta.y)) : nil
    }
}

/// Reads and writes shape layers for `PathEditingTool`. A drag shows its pixels in the live document once they are
/// rendered off the main thread. Every edit ends in `write` or `cancel`. A release can leave the last pixels to the same
/// worker (`finishLater`) and `write` once they are there.
@MainActor
final class ShapeOutlineEditor {
    private struct Edit {
        let outline: ShapeOutline
        let original: LayerContent
        var revision: Int
        var draft: VectorPath
        /// The shape whose pixels the layer holds.
        var shown: ShapeContent
        /// Where the layer has drawn since the edit began.
        var dirty: IntRect?
    }

    /// A finished outline that waits for its pixels.
    private struct Release {
        let shape: ShapeContent
        let settle: @MainActor () -> Void
    }

    /// Outlines whose raster can't cover more than this finish inside the event.
    private static let largestImmediateArea = 65_536.0
    nonisolated static let unsupported = "The path is too complex or contains coordinates outside the supported range."
    private let preview = ShapePreviewRenderer()
    private var cached: ShapeOutline?
    private var edit: Edit?
    private var release: Release?
    private weak var context: (any ToolContext)?

    /// The outline the path tools edit: the active layer's, when it is curved and visible and no path is selected.
    func outline(in document: Document) -> ShapeOutline? {
        guard document.shownPathID == nil, let layer = document.activeLayer, let shape = layer.shapeContent,
              shape.kind.isCubicPath, document.isEffectivelyVisible(layer.id) else { return nil }
        if let cached, cached.layer == layer.id, cached.shape == shape { return cached }
        cached = ShapeOutline(layer)
        return cached
    }

    /// Why a layer's outline can't change (nil: it can).
    static func reason(editing id: LayerID, in document: Document) -> String? {
        guard let layer = document.layer(id) else { return "Select a layer first." }
        if !document.isEffectivelyVisible(id) { return "The layer is hidden." }
        return layer.contentLockReason ?? layer.shapeLockReason
    }

    // MARK: Editing

    func begin(_ outline: ShapeOutline, _ ctx: any ToolContext) {
        guard let layer = ctx.document.layer(outline.layer) else { return }
        edit = Edit(outline: outline, original: layer.content, revision: ctx.structureRevision, draft: outline.path,
                    shown: outline.shape, dirty: Self.bounds(layer))
        release = nil
        context = ctx
    }

    func groupDisclosureDidChange(from previous: Int, to revision: Int) {
        if edit?.revision == previous { edit?.revision = revision }
    }

    /// Shows the edit's pixels when they are ready.
    func show(_ draft: VectorPath, _ ctx: any ToolContext) {
        guard let edit, edit.draft != draft else { return }
        self.edit?.draft = draft
        show(ctx) { draft }
    }

    /// Shows an outline worked out off the main thread.
    func show(_ ctx: any ToolContext, drawing make: @escaping @Sendable () -> VectorPath?) {
        guard let edit else { return }
        let outline = edit.outline
        preview.submit({ make().flatMap(outline.shape) }, colorSpace: ctx.document.colorSpace,
                       format: ctx.document.vectorRasterFormat(edit.outline.layer), retaining: Self.drawn(edit.original)) { [weak self] in
            self?.deliver($0)
        }
    }

    private func deliver(_ result: ShapePreviewRenderer.Result) {
        guard let edit, let ctx = context, preview.isLive(result.generation) else { return }
        if let release, release.shape != result.shape { return }
        if edit.revision == ctx.structureRevision, holdsEdit(edit, ctx) { put(result.shape, result.raster, edit, ctx) }
        guard let release else { return }
        self.release = nil
        release.settle()
    }

    /// Leaves a released outline that is still being drawn to the preview worker, and calls `settle` when its pixels are
    /// in the layer or can't go there any more. Returns false when `write` has nothing slow left to do.
    func finishLater(_ draft: VectorPath, _ ctx: any ToolContext, settle: @escaping @MainActor () -> Void) -> Bool {
        guard ctx.supportsDeferredBrushCommit, let edit, edit.draft == draft, preview.hasPendingResult, holdsEdit(edit, ctx),
              let shape = edit.outline.shape(drawing: draft), shape != edit.shown, movedPixels(shape, draft, edit) == nil,
              !Self.isSmall(shape, draft) else { return false }
        release = Release(shape: shape, settle: settle)
        return true
    }

    /// Waits for the pixels of a released outline.
    func finishRelease() {
        guard release != nil else { return }
        preview.finishLatest()
        release = nil
    }

    /// Whether the raster is sure to be small. Working out what `shape` paints can take as long as drawing it, so this
    /// looks only at a box around the control points and the stroke's reach, which can be far larger than the shape.
    private static func isSmall(_ shape: ShapeContent, _ draft: VectorPath) -> Bool {
        var box = boundingRect(draft.subpaths.flatMap(\.anchors).flatMap { [$0.point, $0.inHandle, $0.outHandle] })
        if let filled = shape.initialPathFillBounds { box = box.union(filled.applying(shape.transform)) }
        let reach = ShapeRenderer.strokeReach(of: shape)
        // Whole pixels, the one the renderer adds on each side, and one more because the points are stored in the shape's
        // own space and can come back a little farther out.
        let raster = box.insetBy(dx: -reach.width, dy: -reach.height).integral.insetBy(dx: -2, dy: -2)
        return raster.width * raster.height <= largestImmediateArea
    }

    /// The pixels the edit began with, when the outline only moved by whole pixels.
    private func movedPixels(_ shape: ShapeContent, _ draft: VectorPath, _ edit: Edit) -> RasterContent? {
        guard shape.initialPathFillBounds == nil, let delta = edit.outline.path.wholePixelMove(to: draft),
              var drawn = Self.drawn(edit.original) else { return nil }
        drawn.offset = drawn.offset + delta
        return drawn
    }

    private static func drawn(_ content: LayerContent?) -> RasterContent? {
        if case .shape(_, let drawn)? = content { drawn } else { nil }
    }

    private func holdsEdit(_ edit: Edit, _ ctx: any ToolContext) -> Bool {
        ctx.document.layer(edit.outline.layer)?.shapeContent == edit.shown
    }

    private func put(_ shape: ShapeContent, _ raster: RasterContent, _ edit: Edit, _ ctx: any ToolContext) {
        ctx.document.updateLayer(edit.outline.layer) { $0.content = .shape(shape, rendered: raster) }
        self.edit?.shown = shape
        let bounds = raster.surface.allocatedBounds?.offset(by: raster.offset)
        let dirty = edit.dirty.union(bounds)
        self.edit?.dirty = dirty
        if let dirty { ctx.invalidate(dirty) }
    }

    /// Writes the finished outline and its pixels. Returns false, with the layer as it was, when they can't be stored.
    func write(_ draft: VectorPath, _ ctx: any ToolContext) -> Bool {
        stopPreview()
        guard let edit, holdsEdit(edit, ctx) else { cancel(ctx); return false }
        guard let shape = edit.outline.shape(drawing: draft) else { return refuse(ctx) }
        return finish(shape, edit, ctx) { movedPixels(shape, draft, edit) }
    }

    private func stopPreview() {
        preview.cancel()
        release = nil
    }

    /// Writes contours in the shape's own space that draw without operations or an initial fill, as `write` does.
    func replaceOutline(with contours: [Subpath], _ ctx: any ToolContext) -> Bool {
        stopPreview()
        guard let edit, holdsEdit(edit, ctx) else { cancel(ctx); return false }
        guard let outline = CubicOutline(subpaths: contours) else { return refuse(ctx) }
        var shape = edit.outline.shape
        shape.kind = .cubicPath(outline)
        shape.initialPathFillBounds = nil
        return finish(shape, edit, ctx)
    }

    /// `drawn` is the shape's pixels when they are already at hand.
    private func finish(_ shape: ShapeContent, _ edit: Edit, _ ctx: any ToolContext, drawn: () -> RasterContent? = { nil }) -> Bool {
        if shape != edit.shown {
            let raster = drawn() ?? Self.render(shape, format: ctx.document.vectorRasterFormat(edit.outline.layer),
                                                retaining: edit.original, ctx)
            put(shape, raster, edit, ctx)
        }
        // The preview can have drawn it, so look at what the layer holds.
        if Self.drawn(ctx.document.layer(edit.outline.layer)?.content)?.surface.tiles.isEmpty == true,
           ShapeRenderer.isTooLarge(shape, colorSpace: ctx.document.colorSpace) {
            return refuse(ctx)
        }
        self.edit = nil
        return true
    }

    private func refuse(_ ctx: any ToolContext) -> Bool {
        cancel(ctx)
        ctx.showMessage(Self.unsupported)
        return false
    }

    /// Puts back the layer the edit began with, or as the current step has it when that changed during the edit: a step
    /// recorded meanwhile holds the outline on show.
    func cancel(_ ctx: any ToolContext) {
        stopPreview()
        guard let edit else { return }
        defer { self.edit = nil }
        guard edit.shown != edit.outline.shape, holdsEdit(edit, ctx) else { return }
        let content = edit.revision == ctx.structureRevision ? edit.original
            : ctx.committedDocument.layer(edit.outline.layer)?.content ?? edit.original
        ctx.document.updateLayer(edit.outline.layer) { $0.content = content }
        if let dirty = edit.dirty { ctx.invalidate(dirty) }
    }

    // MARK: Layers

    /// Why a contour can't start a shape layer (nil: it can).
    static func reasonToDraw(_ ctx: any ToolContext) -> String? {
        let document = ctx.document
        if let reason = PathOps.ShapeAvailability.modeReason(mode: document.colorMode, depth: document.bitDepth) { return reason }
        // The layer goes beside the active one, or inside an active artboard.
        if let active = document.activeLayer,
           let parent = active.artboard == nil ? document.parentID(of: active.id) : active.id,
           !document.isEffectivelyVisible(parent) { return "The layer is hidden." }
        return PathOps.ShapeAvailability.paints(ctx.options.vector, foreground: ctx.foregroundColor)
            ? nil : PathOps.ShapeAvailability.paintReason
    }

    /// Makes a shape layer from a new contour and selects it in place of any document path.
    func create(_ path: VectorPath, _ ctx: any ToolContext) -> LayerID? {
        guard let outline = CubicOutline(subpaths: path.subpaths) else { ctx.showMessage(Self.unsupported); return nil }
        let shape = ctx.options.vector.styledShape(.cubicPath(outline), rect: .zero, document: ctx.document,
                                                   foreground: ctx.foregroundColor)
        let raster = path.hasSegments ? Self.render(shape, format: ctx.document.pixelFormat, ctx) : ctx.document.makeRaster()
        if raster.surface.tiles.isEmpty, ShapeRenderer.isTooLarge(shape, colorSpace: ctx.document.colorSpace) {
            ctx.showMessage(Self.unsupported)
            return nil
        }
        let layer = PathOps.insertShape(shape, raster, in: &ctx.document)
        ctx.document.activePathID = nil
        if let bounds = Self.bounds(layer) { ctx.invalidate(bounds) }
        return layer.id
    }

    /// Deletes a layer whose outline has nothing left to draw. Returns false when it has to stay.
    func remove(_ id: LayerID, _ ctx: any ToolContext) -> Bool {
        cancel(ctx)
        if let reason = ctx.document.lastLayerDeletionReason(removing: [id]) { ctx.showMessage(reason); return false }
        let next = ctx.document.neighbor(of: id, removing: [id])
        let dirty = ctx.document.layer(id).flatMap(Self.bounds)
        ctx.document.removeLayer(id)
        ctx.document.setActiveLayer(next ?? ctx.document.layers.last?.id)
        if let dirty { ctx.invalidate(dirty) }
        return true
    }

    private static func bounds(_ layer: Layer) -> IntRect? {
        layer.raster.flatMap { $0.surface.allocatedBounds?.offset(by: $0.offset) }
    }

    private static func render(_ shape: ShapeContent, format: PixelFormat, retaining original: LayerContent? = nil,
                               _ ctx: any ToolContext) -> RasterContent {
        ShapeRenderer.render(shape, colorSpace: ctx.document.colorSpace, format: format, retaining: drawn(original))
    }
}
