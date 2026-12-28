// The transform commands while a path tool is active: what they act on, the open box and its one history step.
import ChromaCore
import CoreGraphics
import Foundation

/// What the transform commands do with the path the active path tool works on.
public struct PathTransformFacts: Equatable, Sendable {
    /// Some anchors move and the rest of their contours stay.
    public let movesPoints: Bool
    /// Why nothing can be transformed (nil: it can).
    public let reason: String?
    /// The same for Perspective and Distort.
    public let perspectiveReason: String?

    private static let warpReason = "Warp bends layers, not paths. Choose the Move tool first."

    public func reason(for mode: TransformMode?) -> String? {
        mode == .warp ? Self.warpReason : mode?.usesProjectiveCorners == true ? perspectiveReason : reason
    }

    public func reason(for operation: TransformRepeat) -> String? {
        operation.isWarp ? Self.warpReason : operation.isProjective ? perspectiveReason : reason
    }
}

extension PathEditingTool: TransformHost {
    var openBox: TransformBox? { transform }

    func turnReason(_ ctx: any ToolContext) -> String? { nil }

    func groupDisclosureDidChange(from previous: Int, to revision: Int, update: (inout Document) -> Void) {
        guard let transform, transform.revision == previous else { return }
        transform.revision = revision
        shapes.groupDisclosureDidChange(from: previous, to: revision)
        masks.groupDisclosureDidChange(from: previous, to: revision)
    }

    func isCurrent(_ transform: PathTransform, _ ctx: any ToolContext) -> Bool {
        guard transform.revision == ctx.structureRevision else { return false }
        switch transform.target {
        case .path: return ctx.document.path(transform.original.id) != nil
        case .shape(let layer): return ctx.document.layer(layer)?.shapeContent != nil
        case .mask(let layer): return ctx.document.layer(layer)?.vectorMask != nil
        }
    }

    func hasStaleState(_ ctx: any ToolContext) -> Bool { transform.map { !isCurrent($0, ctx) } ?? false }

    func discardIfStale(_ ctx: any ToolContext) {
        guard let transform, !isCurrent(transform, ctx) else { return }
        endTransform(ctx)
    }

    // MARK: What there is to transform

    /// Nil when the path tools have nothing here, so the transform commands take the layers. A lookup unless the path or
    /// what is selected changed.
    func transformFacts(_ ctx: any ToolContext) -> PathTransformFacts? {
        if let transform { return facts(transform.scope, nil) }
        let document = ctx.document
        if document.isVectorMaskActive, document.activeLayer?.vectorMask?.path.isEmpty == false,
           let reason = VectorMaskOutlineEditor.reason(document) { return facts(nil, reason) }
        if document.shownPathID == nil, let layer = document.activeLayer, layer.shapeContent?.kind.isCubicPath == true,
           let reason = ShapeOutlineEditor.reason(editing: layer.id, in: document) { return facts(nil, reason) }
        guard let path = target(ctx), let scope = scope(of: path) else { return nil }
        return facts(scope, nil)
    }

    private func facts(_ scope: PathTransformScope?, _ reason: String?) -> PathTransformFacts {
        PathTransformFacts(movesPoints: scope?.points.isEmpty == false, reason: reason,
                           perspectiveReason: reason ?? scope?.perspectiveReason)
    }

    /// What Path Selection or Direct Selection has selected, or the whole path. The anchors the other path tools mark are
    /// the last ones they touched, not a choice.
    private func scope(of path: VectorPath) -> PathTransformScope? {
        let selects = tracks(path)
        let contours = selects && id == .pathSelection ? selectedSubpaths : []
        let anchors = selects && id == .directSelection ? selected : []
        if let last = lastScope, last.path == path, last.contours == contours, last.anchors == anchors { return last.scope }
        let scope = PathTransformScope(path, contours: contours, anchors: anchors)
        lastScope = (path, contours, anchors, scope)
        return scope
    }

    // MARK: The box

    func beginTransform(_ mode: TransformMode?, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        if transform == nil { cancelPending(ctx) }
        guard let facts = transformFacts(ctx) else { ctx.showMessage("Draw or select a path first."); return }
        if let reason = facts.reason(for: mode) { ctx.showMessage(reason); return }
        if let transform {
            if let mode { transform.setMode(mode, in: ctx) }
        } else {
            transform = makeTransform(mode ?? .scale, readout, ctx)
            if transform != nil { readout.box = Revision.next() }
        }
        ctx.invalidateOverlay()
    }

    /// Applies a turn, a flip or an earlier transform as one step.
    func applyTransform(_ operation: TransformRepeat, named name: String, _ ctx: any ToolContext) {
        cancelPending(ctx)
        guard let facts = transformFacts(ctx) else { ctx.showMessage("Draw or select a path first."); return }
        if let reason = facts.reason(for: operation) { ctx.showMessage(reason); return }
        guard let transform = makeTransform(.scale, nil, ctx) else { return }
        let quad = operation.quad(in: transform.source) { $0.affine(around: transform.source.midpoint) }
        if !transform.present(quad, in: ctx), !transform.matches(quad, transform.quad),
           ImageMapping(source: transform.source, quad: quad) == nil { ctx.showMessage("The transform does not fit these bounds.") }
        finish(transform, named: name, repeating: operation, ctx)
        ctx.invalidateOverlay()
    }

    private func makeTransform(_ mode: TransformMode, _ readout: TransformReadout?, _ ctx: any ToolContext) -> PathTransform? {
        ctx.finishReleasedPaint()
        sync(ctx)
        guard let path = trackedPath, let scope = scope(of: path) else { return nil }
        let target: PathTransform.Target
        if let layer = trackedLayer {
            guard let outline = shapes.outline(in: ctx.document) else { return nil }
            shapes.begin(outline, ctx)
            target = .shape(layer)
        } else if ctx.document.isVectorMaskActive, let layer = ctx.document.activeLayerID {
            guard masks.begin(ctx) else { return nil }
            target = .mask(layer)
        } else {
            target = .path
        }
        return PathTransform(path, scope: scope, target: target, revision: ctx.structureRevision, mode: mode,
                             readout: readout) { [weak self, weak ctx] placement in
            guard let self, let ctx else { return }
            let draw: @Sendable () -> VectorPath? = { try? placement(path) }
            switch target {
            case .path: break
            case .shape: shapes.show(ctx, drawing: draw)
            case .mask: masks.show(ctx, drawing: draw)
            }
        }
    }

    func commitTransform(_ ctx: any ToolContext) {
        discardIfStale(ctx)
        takeTyped(ctx)
        guard let transform else { return }
        self.transform = nil
        if let operation = transform.repeatOperation(interpolation: ctx.options.selection.interpolation) {
            finish(transform, named: transform.name, repeating: operation, ctx)
        } else {
            cancelEdits(ctx)
        }
        ctx.invalidateOverlay()
    }

    /// Writes the path where the box has put it.
    private func finish(_ transform: PathTransform, named name: String, repeating operation: TransformRepeat, _ ctx: any ToolContext) {
        transform.stopPreview()
        guard transform.changed, let placement = transform.placement else { cancelEdits(ctx); return }
        guard let draft = try? placement(transform.original), !draft.usesBooleanGeometry || CubicOutline(subpaths: draft.subpaths) != nil else {
            cancelEdits(ctx)
            ctx.showMessage(ShapeOutlineEditor.unsupported)
            return
        }
        guard draft != transform.original else { cancelEdits(ctx); return }
        switch transform.target {
        case .path: ctx.document.editPath(draft)
        case .shape: guard shapes.write(draft, ctx) else { return }
        case .mask: guard masks.write(draft, ctx) else { return }
        }
        let keepsSelection = tracks(transform.original) && !selected.isEmpty && (id == .pathSelection || id == .directSelection)
        track(target(ctx), ctx)
        if !placement.isAffine {
            // Fitted curves can have more anchors.
            selected = !keepsSelection ? [] : Set(transform.scope.contours.flatMap { s in
                draft.subpaths[s].anchors.indices.map { PathAnchorIndex(subpath: s, anchor: $0) }
            })
        }
        hover = nil
        ctx.commitTransform(name, repeating: operation, exact: false)
    }

    /// Closes the box and puts back what it showed.
    func endTransform(_ ctx: any ToolContext) {
        guard let transform else { return }
        transform.stopPreview()
        self.transform = nil
        cancelEdits(ctx)
        ctx.invalidateOverlay()
    }

    /// Before a command: applies the transform, or drops it when the command deletes the layer it edits.
    func resolveTransform(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        switch transform?.target {
        case .shape(let layer) where layers.contains(layer), .mask(let layer) where layers.contains(layer): endTransform(ctx)
        default: commitTransform(ctx)
        }
    }

    func transformOverlay(_ transform: PathTransform, _ ctx: any ToolContext) -> [OverlayItem] {
        let (path, keepsAnchors) = transform.outline()
        let marks = keepsAnchors && tracks(transform.original) ? selected : []
        return [.pathGeometry(path, selected: marks)] + transform.overlay(zoom: ctx.viewport.zoom)
    }

    /// Returns whether the open box takes the key. Nothing but Return and Escape does something to it, and Delete must not
    /// reach the layer.
    func transformKey(_ key: ToolKey, _ ctx: any ToolContext) -> Bool {
        switch key {
        case .return: commitTransform(ctx)
        case .escape: endTransform(ctx)
        case .delete: break
        default: return false
        }
        return true
    }
}

public extension PathTools {
    /// What the transform commands do while path tool `id` is active, or nil when they take the layers. `tool` is the
    /// context's, if it has one already.
    @MainActor static func transformFacts(for id: ToolID, tool: (any Tool)?, in ctx: any ToolContext) -> PathTransformFacts? {
        guard contains(id) else { return nil }
        return (tool as? PathEditingTool ?? PathEditingTool(id)).transformFacts(ctx)
    }

    /// Opens a box around the path, or changes what dragging the open one does.
    @MainActor static func beginTransform(with id: ToolID, mode: TransformMode? = nil, in ctx: any ToolContext) {
        (ctx.tool(for: id) as? PathEditingTool)?.beginTransform(mode, ctx)
    }

    /// Applies a turn, a flip or an earlier transform to the path as one step.
    @MainActor static func applyTransform(_ operation: TransformRepeat, named name: String, with id: ToolID, in ctx: any ToolContext) {
        (ctx.tool(for: id) as? PathEditingTool)?.applyTransform(operation, named: name, ctx)
    }

    /// Drops an open transform of a path that is about to be deleted. A vector mask goes by its layer's ID.
    @MainActor static func discardTransform(ofPath path: UUID, in ctx: any ToolContext) {
        for id in ids {
            guard let tool = ctx.pendingTool(for: id) as? PathEditingTool, let transform = tool.transform,
                  transform.original.id == path else { continue }
            if case .shape = transform.target { continue }
            tool.endTransform(ctx)
        }
    }

    internal static let ids = ToolID.allCases.filter(contains)
}
