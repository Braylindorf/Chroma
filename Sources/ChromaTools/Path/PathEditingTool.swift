import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class PathEditingTool: Tool, SnapFeedbackProviding {
    private enum Edit {
        case append(PathAnchorIndex, closing: Bool, curvature: Bool)
        case freeform
        case insert(PathAnchorIndex, CGFloat)
        case delete(PathAnchorIndex)
        case convert(PathAnchorIndex)
        case handle(PathAnchorIndex, incoming: Bool, independent: Bool)
        case anchors(Set<PathAnchorIndex>, curvature: Bool)
        case subpaths(Set<Int>, duplicate: Bool)
        case marquee(Set<PathAnchorIndex>, CGAffineTransform)
    }

    /// What a gesture writes.
    private enum Destination {
        case path
        case shape(LayerID)
        /// The active layer's vector mask.
        case mask
        case newShape
    }

    private struct Gesture {
        let revision: Int
        let destination: Destination
        let original: VectorPath
        let start: CGPoint
        let edit: Edit
        var draft: VectorPath
        var selected: Set<PathAnchorIndex>
        var selectedSubpaths: Set<Int>
        var drawing: Int?
        var trace: [CGPoint] = []
        var marquee: CGRect?
        var moved = false
    }

    let id: ToolID
    private var gesture: Gesture?
    /// `gesture` was released and commits once the preview worker has drawn its shape.
    private var isReleased = false
    private lazy var magneticTrace = MagneticTraceGesture()
    private var magneticGesture: Gesture?
    var trackedPath: VectorPath?
    /// The shape layer `trackedPath` is the outline of (nil: it is a document path or a vector mask).
    var trackedLayer: LayerID?
    var selected: Set<PathAnchorIndex> = []
    var selectedSubpaths: Set<Int> = []
    private var drawing: Int?
    private var pointer: CGPoint?
    private var modifiers: ToolModifiers = []
    var hover: PathHit?
    let shapes = ShapeOutlineEditor()
    let masks = VectorMaskOutlineEditor()
    let merge = ContourMerge()
    /// The shape layer being drawn. It outlives closing and undo, which can leave the contour open again.
    private var contourLayer: LayerID?
    /// The same for a contour drawn on a path. Undo can take the whole contour away, and Redo bring it back.
    private var contourPath: (path: UUID, subpath: Int)?
    /// Shape layers this tool began. One with a single anchor draws nothing and goes when drawing ends.
    private var begun: Set<LayerID> = []

    /// The open Free Transform of the path.
    var transform: PathTransform? {
        didSet { if transform == nil { readout.close() } }
    }
    let readout = TransformReadout()
    /// What the transform commands move, for the path and selection it was worked out for.
    var lastScope: (path: VectorPath, contours: Set<Int>, anchors: Set<PathAnchorIndex>, scope: PathTransformScope?)?

    init(_ id: ToolID) { self.id = id }
    var hasPendingState: Bool { gesture != nil || magneticGesture != nil || transform != nil }
    var snapFeedback: SnapFeedback? { transform?.snapFeedback }

    private var effectiveID: ToolID {
        guard id == .pen else { return id }
        if modifiers.contains(.command) { return .directSelection }
        if modifiers.contains(.option) { return .convertPoint }
        return .pen
    }

    private static func draws(_ id: ToolID) -> Bool { id == .pen || id == .curvaturePen || id == .freeformPen }

    /// The selected document path or vector mask, or the outline of the active curved shape layer.
    func target(_ ctx: any ToolContext) -> VectorPath? {
        ctx.document.activePath ?? shapes.outline(in: ctx.document)?.path
    }

    func track(_ path: VectorPath?, _ ctx: any ToolContext) {
        trackedPath = path
        trackedLayer = path != nil && ctx.document.activePath == nil ? ctx.document.activeLayerID : nil
    }

    /// Whether the tool's selection means the contours of `path`, however they combine.
    func tracks(_ path: VectorPath) -> Bool {
        guard let trackedPath else { return false }
        return trackedPath == path || trackedPath.hasSameContours(as: path)
    }

    func sync(_ ctx: any ToolContext) {
        let path = target(ctx)
        if trackedPath != path, let path, tracks(path) {
            // Undo and Redo of an operation leave the contours, and so what is selected, as they are.
            track(path, ctx)
        } else if trackedPath != path {
            track(path, ctx)
            drawing = nil
            selected = []
            selectedSubpaths = []
            hover = nil
            resumeContour(ctx)
        }
        guard drawing != nil, contour(ctx) == nil else { return }
        // Path | Shape changed while a contour was open.
        endContour()
        discardUnfinishedLayer(ctx)
        track(target(ctx), ctx)
    }

    /// Undo and redo step through a contour's anchors, so drawing goes on from the state they show.
    private func resumeContour(_ ctx: any ToolContext) {
        guard let subpaths = trackedPath?.subpaths else { return }
        guard let layer = trackedLayer else {
            guard let contour = contourPath, contour.path == trackedPath?.id else { contourPath = nil; return }
            if contour.subpath == subpaths.count - 1, !subpaths[contour.subpath].isClosed { drawing = contour.subpath }
            return
        }
        if isUnfinished(layer, ctx) { contourLayer = layer }
        guard contourLayer == layer else { contourLayer = nil; return }
        if subpaths.count == 1, !subpaths[0].isClosed { drawing = 0 }
    }

    private func isUnfinished(_ id: LayerID, _ ctx: any ToolContext) -> Bool {
        guard begun.contains(id), case .cubicPath(let outline)? = ctx.document.layer(id)?.shapeContent?.kind else { return false }
        return outline.subpaths.count == 1 && outline.subpaths[0].anchors.count == 1
    }

    /// The open contour the next click continues. Path and Shape each continue only their own.
    private func contour(_ ctx: any ToolContext) -> Int? {
        (trackedLayer != nil) == (ctx.options.vector.penOutput == .shape) ? drawing : nil
    }

    private func endContour() {
        drawing = nil
        contourLayer = nil
        contourPath = nil
        selected = []
        selectedSubpaths = []
    }

    func discardUnfinishedLayer(_ ctx: any ToolContext) {
        guard let layer = ctx.document.activeLayerID, isUnfinished(layer, ctx) else { return }
        endContour()
        trackedPath = nil
        trackedLayer = nil
        if !ctx.takeBackStep(adding: layer), shapes.remove(layer, ctx) { ctx.commit("Delete Path Components") }
        ctx.invalidateOverlay()
    }

    private func transform(_ ctx: any ToolContext) -> CGAffineTransform {
        ctx.viewport.transform(viewSize: ctx.viewSize)
    }

    private func hit(_ path: VectorPath, at point: CGPoint, _ ctx: any ToolContext) -> PathHit? {
        let tool = effectiveID
        let handles = tool == .directSelection && path.id == trackedPath?.id ? selected : []
        return path.hit(point, transform: transform(ctx), handles: handles,
                        allHandles: tool == .convertPoint, interior: tool == .pathSelection)
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        finishRelease(ctx)
        discardIfStale(ctx)
        if let transform {
            takeTyped(ctx)
            transform.mouseDown(e.location, zoom: ctx.viewport.zoom, option: e.modifiers.contains(.option),
                                snapper: ctx.makeSnapper(excluding: transform.snapExclusions))
            return
        }
        if id == .freeformPen, magneticGesture != nil || (e.input?.options ?? ctx.options).path.magnetic {
            magneticDown(e, ctx)
            return
        }
        cancelPending(ctx)
        ctx.finishReleasedPaint()
        sync(ctx)
        modifiers = e.modifiers
        pointer = e.location
        let tool = effectiveID
        var path = self.target(ctx)
        var destination = ctx.document.isVectorMaskActive ? .mask : trackedLayer.map(Destination.shape) ?? .path
        var target = path.flatMap { hit($0, at: e.location, ctx) }
        if target == nil, tool == .pathSelection || tool == .directSelection {
            var candidates = ctx.document.paths
            if let work = ctx.document.workPath { candidates.append(work) }
            for candidate in candidates.reversed() where candidate.id != path?.id {
                if let found = hit(candidate, at: e.location, ctx) {
                    path = candidate
                    destination = .path
                    target = found
                    break
                }
            }
        }

        if Self.draws(tool), path == nil { path = VectorPath(name: "Work Path") }
        guard var path else {
            let curved = ctx.document.activeLayer?.shapeContent?.kind.isCubicPath == true
            let reason = curved ? ctx.document.activeLayerID.flatMap { ShapeOutlineEditor.reason(editing: $0, in: ctx.document) } : nil
            ctx.showMessage(reason ?? "Draw or select a path first.")
            return
        }
        let extending = path == trackedPath ? contour(ctx) : nil
        let prior = path == trackedPath ? selected : []
        let priorSubpaths = path == trackedPath ? selectedSubpaths : []
        var marks = prior, subpaths = priorSubpaths
        var edit: Edit
        switch (tool, target) {
        case (.pen, .anchor(let index)) where index.subpath == extending && index.anchor == 0
            && path.subpaths[index.subpath].anchors.count > 1:
            edit = .append(index, closing: true, curvature: false)
        case (.pen, .anchor(let index)) where ctx.options.path.autoAddDelete && extending == nil:
            edit = .delete(index)
        case (.deleteAnchorPoint, .anchor(let index)):
            edit = .delete(index)
        case (.pen, .segment(let index, let t)) where ctx.options.path.autoAddDelete && extending == nil:
            edit = .insert(index, t)
        case (.addAnchorPoint, .segment(let index, let t)):
            edit = .insert(index, t)
        case (.curvaturePen, .anchor(let index)) where index.subpath == extending && index.anchor == 0
            && path.subpaths[index.subpath].anchors.count > 2 && e.clickCount == 1 && !e.modifiers.contains(.option):
            edit = .append(index, closing: true, curvature: true)
        case (.curvaturePen, .anchor(let index)):
            marks = [index]
            edit = e.clickCount > 1 || e.modifiers.contains(.option)
                ? .convert(index) : .anchors(marks, curvature: true)
        case (.pen, _), (.curvaturePen, _):
            let s = extending ?? path.subpaths.count
            let a = extending.map { path.subpaths[$0].anchors.count } ?? 0
            edit = .append(PathAnchorIndex(subpath: s, anchor: a), closing: false, curvature: tool == .curvaturePen)
        case (.freeformPen, _):
            edit = .freeform
        case (.convertPoint, .anchor(let index)):
            marks = [index]
            edit = .convert(index)
        case (.convertPoint, .handle(let index, let incoming)):
            edit = .handle(index, incoming: incoming, independent: true)
        case (.directSelection, .handle(let index, let incoming)):
            edit = .handle(index, incoming: incoming, independent: e.modifiers.contains(.option))
        case (.directSelection, .anchor(let index)):
            if e.modifiers.contains(.shift) { marks.insert(index) }
            else if !marks.contains(index) { marks = [index] }
            edit = .anchors(marks, curvature: false)
        case (.directSelection, .segment(let index, _)):
            let end = path.subpaths[index.subpath].successor(index.anchor)
            let pair: Set<PathAnchorIndex> = [index, PathAnchorIndex(subpath: index.subpath, anchor: end)]
            marks = e.modifiers.contains(.shift) ? prior.union(pair) : pair
            edit = .anchors(marks, curvature: false)
        case (.directSelection, nil):
            marks = e.modifiers.contains(.shift) ? marks : []
            edit = .marquee(marks, transform(ctx))
        case (.pathSelection, .some(let hit)):
            if e.modifiers.contains(.shift) { subpaths.insert(hit.subpath) }
            else if !subpaths.contains(hit.subpath) { subpaths = [hit.subpath] }
            edit = .subpaths(subpaths, duplicate: e.modifiers.contains(.option))
        case (.pathSelection, nil):
            selectedSubpaths = []
            selected = []
            ctx.invalidateOverlay()
            return
        default:
            ctx.showMessage(tool == .addAnchorPoint ? "Click a path segment to add an anchor." : "Click an anchor or handle on the active path.")
            return
        }

        if extending == nil, startsContour(edit) {
            // A new contour goes where Path | Shape says, whatever outline is showing.
            if ctx.options.vector.penOutput == .shape {
                if let reason = ShapeOutlineEditor.reasonToDraw(ctx) { ctx.showMessage(reason); return }
                destination = .newShape
                path = VectorPath(name: "Shape")
            } else if case .shape = destination {
                destination = .path
                path = VectorPath(name: "Work Path")
            }
            if path.isEmpty, case .append(_, let closing, let curvature) = edit {
                edit = .append(PathAnchorIndex(subpath: path.subpaths.count, anchor: 0), closing: closing, curvature: curvature)
            }
        } else if case .shape(let layer) = destination {
            if let reason = ShapeOutlineEditor.reason(editing: layer, in: ctx.document) { ctx.showMessage(reason); return }
            if let outline = shapes.outline(in: ctx.document) { shapes.begin(outline, ctx) }
        }
        if case .mask = destination, !masks.begin(ctx) { return }

        gesture = Gesture(revision: ctx.structureRevision, destination: destination, original: path, start: e.location, edit: edit,
                          draft: path, selected: marks, selectedSubpaths: subpaths, drawing: extending,
                          trace: tool == .freeformPen ? [e.location] : [])
        update(e, ctx)
        ctx.invalidateOverlay()
    }

    private func magneticDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if magneticGesture != nil {
            if magneticTrace.matches(ctx) {
                if magneticTrace.click(event, ctx) { finishMagnetic(closed: true, ctx) }
                return
            }
            cancelPending(ctx)
        }
        guard ctx.document.bounds.contains(event.pixel) else { return }
        cancelPending(ctx)
        ctx.finishReleasedPaint()
        let output = ctx.options.vector.penOutput
        let path: VectorPath
        let destination: Destination
        if output == .shape {
            if let reason = ShapeOutlineEditor.reasonToDraw(ctx) { ctx.showMessage(reason); return }
            path = VectorPath(name: "Shape")
            destination = .newShape
        } else {
            path = ctx.document.activePath ?? ctx.document.workPath ?? VectorPath(name: "Work Path")
            destination = ctx.document.isVectorMaskActive ? .mask : .path
            if case .mask = destination, let reason = VectorMaskOutlineEditor.reason(ctx.document) { ctx.showMessage(reason); return }
        }
        let options = (event.input?.options ?? ctx.options).path
        guard magneticTrace.begin(event, width: options.magneticWidth, contrast: options.magneticContrast,
                                  frequency: options.magneticFrequency, ctx) else { return }
        magneticGesture = Gesture(revision: ctx.structureRevision, destination: destination, original: path,
                                  start: event.location, edit: .freeform, draft: path, selected: [],
                                  selectedSubpaths: [])
        ctx.invalidateOverlay()
    }

    private func finishMagnetic(closed: Bool, _ ctx: any ToolContext) {
        guard var g = magneticGesture else { return }
        magneticGesture = nil
        g.trace = magneticTrace.takePoints(ctx)
        defer { ctx.invalidateOverlay() }
        guard g.trace.count >= (closed ? 3 : 2) else { return }
        if case .newShape = g.destination, let reason = ShapeOutlineEditor.reasonToDraw(ctx) {
            ctx.showMessage(reason)
            return
        }
        if case .mask = g.destination, !masks.begin(ctx) { return }
        finish(g, closesTrace: closed, ctx)
    }

    private func startsContour(_ edit: Edit) -> Bool {
        switch edit {
        case .append(_, let closing, _): !closing
        case .freeform: true
        default: false
        }
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        if let transform { transform.update(e, ctx); return }
        if magneticGesture != nil {
            guard magneticTrace.matches(ctx) else { cancelPending(ctx); return }
            magneticTrace.mouseDragged(e, ctx)
            return
        }
        update(e, ctx)
        ctx.invalidateOverlay()
    }

    // All feedback belongs to the gesture. The document is written once on release; a shape's pixels and a vector mask
    // follow the drag.
    private func update(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard !isReleased, let revision = gesture?.revision else { return }
        guard revision == ctx.structureRevision else { cancelPending(ctx); return }
        let map = transform(ctx)
        if let last = gesture?.trace.last {
            if pathLength(e.location.applying(map) - last.applying(map)) >= 1 {
                gesture?.trace.append(e.location)
            }
            return
        }
        guard var g = gesture else { return }
        let delta = e.location - g.start
        let distance = pathLength(e.location.applying(map) - g.start.applying(map))
        if distance >= 2 { g.moved = true }
        g.draft = g.original
        switch g.edit {
        case .append(let index, let closing, let curvature):
            let s = index.subpath, a = index.anchor
            if s == g.draft.subpaths.count { g.draft.subpaths.append(Subpath()) }
            var sub = g.draft.subpaths[s]
            if closing {
                sub.isClosed = true
                if g.moved && !curvature {
                    sub.anchors[a].setTangent(to: pathConstrained(sub.anchors[a].point + delta,
                                                                  from: sub.anchors[a].point, modifiers: e.modifiers))
                }
            } else {
                let origin = sub.anchors.last?.point ?? g.start
                let point = pathConstrained(g.start, from: origin, modifiers: modifiers)
                var anchor = PathAnchor(point, kind: curvature && !modifiers.contains(.option) ? .smooth : .corner)
                if !curvature && g.moved {
                    anchor.setTangent(to: pathConstrained(point + delta, from: point, modifiers: e.modifiers))
                    if e.modifiers.contains(.option) {
                        anchor.inHandle = point
                        anchor.kind = .corner
                    }
                }
                sub.anchors.append(anchor)
            }
            if curvature { sub.updateCurvature() }
            g.draft.subpaths[s] = sub
            g.selected = [index]
            g.drawing = closing ? nil : s
        case .insert(let index, let t):
            g.draft.subpaths[index.subpath].splitSegment(index.anchor, at: clamp(t, 0.001, 0.999))
            g.selected = [PathAnchorIndex(subpath: index.subpath, anchor: index.anchor + 1)]
            g.drawing = nil
        case .delete(let index):
            g.draft.subpaths[index.subpath].deleteAnchor(index.anchor)
            g.draft.subpaths.removeAll { $0.anchors.isEmpty }
            g.selected = []
            g.drawing = nil
        case .convert(let index):
            var anchor = g.original.subpaths[index.subpath].anchors[index.anchor]
            if g.moved {
                let end = pathConstrained(anchor.point + delta, from: anchor.point, modifiers: e.modifiers)
                if id == .pen, anchor.kind == .smooth {
                    anchor.setHandle(end, incoming: false, independent: true)
                } else {
                    anchor.setTangent(to: end)
                }
            } else if id == .curvaturePen {
                anchor = PathAnchor(anchor.point, kind: anchor.kind == .smooth ? .corner : .smooth)
            } else if anchor.kind == .smooth || anchor.hasInHandle || anchor.hasOutHandle {
                anchor = PathAnchor(anchor.point)
            }
            g.draft.subpaths[index.subpath].anchors[index.anchor] = anchor
            if id == .curvaturePen { g.draft.subpaths[index.subpath].updateCurvature() }
        case .handle(let index, let incoming, let independent):
            if g.moved {
                var anchor = g.original.subpaths[index.subpath].anchors[index.anchor]
                let old = incoming ? anchor.inHandle : anchor.outHandle
                let target = pathConstrained(old + delta, from: anchor.point, modifiers: e.modifiers)
                anchor.setHandle(target, incoming: incoming, independent: independent || e.modifiers.contains(.option))
                g.draft.subpaths[index.subpath].anchors[index.anchor] = anchor
            }
        case .anchors(let indices, let curvature):
            if g.moved {
                for i in indices {
                    g.draft.subpaths[i.subpath].anchors[i.anchor].translate(by: delta)
                }
                if curvature {
                    for s in Set(indices.map(\.subpath)) { g.draft.subpaths[s].updateCurvature() }
                }
            }
        case .subpaths(let indices, let duplicate):
            let ordered = indices.sorted()
            var result = indices
            if g.moved {
                if duplicate {
                    result = Set(g.draft.subpaths.count..<(g.draft.subpaths.count + ordered.count))
                    g.draft.subpaths += ordered.map { g.original.subpaths[$0] }
                }
                for s in result {
                    for a in g.draft.subpaths[s].anchors.indices {
                        g.draft.subpaths[s].anchors[a].translate(by: delta)
                    }
                }
            }
            g.selectedSubpaths = result
            g.selected = Set(result.flatMap { s in
                g.draft.subpaths[s].anchors.indices.map { PathAnchorIndex(subpath: s, anchor: $0) }
            })
        case .marquee(let base, let transform):
            let a = g.start.applying(transform), b = e.location.applying(transform)
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
            g.selected = base
            if g.moved {
                g.marquee = rect
                for s in g.draft.subpaths.indices {
                    for (i, anchor) in g.draft.subpaths[s].anchors.enumerated()
                        where rect.contains(anchor.point.applying(transform)) {
                        g.selected.insert(PathAnchorIndex(subpath: s, anchor: i))
                    }
                }
            }
        case .freeform: break
        }
        gesture = g
        switch g.destination {
        case .shape: shapes.show(g.draft, ctx)
        case .mask: masks.show(g.draft, ctx)
        case .path, .newShape: break
        }
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard !isReleased else { return }
        discardIfStale(ctx)
        if let transform {
            transform.update(event, ctx)
            transform.endDrag()
            ctx.invalidateOverlay()
            return
        }
        if magneticGesture != nil {
            guard magneticTrace.matches(ctx) else { cancelPending(ctx); return }
            magneticTrace.mouseUp(event, ctx)
            return
        }
        update(event, ctx)
        if let last = gesture?.trace.last, last != event.location {
            gesture?.trace.append(event.location)
        }
        if let g = gesture, case .shape = g.destination, g.draft != g.original, g.drawing != nil || g.draft.hasSegments,
           shapes.finishLater(g.draft, ctx, settle: { [weak self, weak ctx] in if let ctx { self?.commitGesture(ctx) } }) {
            isReleased = true
            hover = nil
            ctx.invalidateOverlay()
            return
        }
        commitPending(ctx)
    }

    /// Commits an outline whose pixels were still being drawn when it was released.
    private func finishRelease(_ ctx: any ToolContext) {
        guard isReleased else { return }
        shapes.finishRelease()
        // Nothing arrived, so the outline is drawn now.
        if isReleased { commitGesture(ctx) }
    }

    private func commitGesture(_ ctx: any ToolContext) {
        isReleased = false
        guard let g = gesture else { return }
        gesture = nil
        finish(g, ctx)
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) { finishRelease(ctx) }

    func commitPending(_ ctx: any ToolContext) {
        if transform != nil { commitTransform(ctx); return }
        if magneticGesture != nil { finishMagnetic(closed: false, ctx); return }
        if isReleased { finishRelease(ctx) } else { commitGesture(ctx) }
    }

    private func finish(_ gesture: Gesture, closesTrace: Bool? = nil, _ ctx: any ToolContext) {
        var g = gesture
        guard g.revision == ctx.structureRevision else { cancelEdits(ctx); ctx.invalidateOverlay(); return }
        if case .freeform = g.edit {
            guard g.trace.count > 1, let first = g.trace.first, let last = g.trace.last else {
                cancelEdits(ctx)
                ctx.invalidateOverlay()
                return
            }
            let map = transform(ctx)
            let close = closesTrace ?? (g.trace.count >= 4 && pathLength(first.applying(map) - last.applying(map)) < 6)
            if close, first != last { g.trace.append(first) }
            let option = ctx.options.path.curveFit
            let tolerance = option.isFinite ? clamp(option, 0.2, 10) : 2
            var anchors = PathFit.fit(g.trace, tolerance: tolerance)
            if closesTrace != nil, anchors.count < 2 { cancelEdits(ctx); return }
            let closed = close && anchors.count > 2
            if closed, let last = anchors.popLast() { anchors[0].inHandle = last.inHandle }
            g.draft.subpaths.append(Subpath(anchors: anchors, isClosed: closed))
            let sub = g.draft.subpaths.count - 1
            g.selected = Set(anchors.indices.map { PathAnchorIndex(subpath: sub, anchor: $0) })
            g.drawing = nil
        }
        let changed = g.draft != g.original
        switch g.destination {
        case .path:
            if changed { ctx.document.editPath(g.draft) }
            else if ctx.document.activePathID != g.draft.id, ctx.document.path(g.draft.id) != nil {
                let id = g.draft.id
                ctx.modifyWithoutHistory { $0.activePathID = id }
            }
        case .newShape:
            guard let layer = shapes.create(g.draft, ctx) else { ctx.invalidateOverlay(); return }
            contourLayer = g.drawing == nil ? nil : layer
            begun.insert(layer)
        case .shape(let layer):
            if !changed { shapes.cancel(ctx) }
            else if !writeShape(g.draft, to: layer, drawing: g.drawing != nil, ctx) { ctx.invalidateOverlay(); return }
        case .mask:
            if !changed { masks.cancel(ctx) }
            else if !masks.write(g.draft, ctx) { ctx.invalidateOverlay(); return }
        }
        track(target(ctx), ctx)
        let kept = trackedPath != nil
        selected = kept ? g.selected : []
        selectedSubpaths = kept ? g.selectedSubpaths : []
        drawing = kept ? g.drawing : nil
        if trackedLayer == nil, let drawing { contourPath = (g.draft.id, drawing) }
        hover = nil
        if changed { commit(g, ctx) }
        ctx.invalidateOverlay()
    }

    /// Writes an edited outline, or deletes its layer when no contour has a segment left and none is being drawn.
    private func writeShape(_ draft: VectorPath, to layer: LayerID, drawing: Bool, _ ctx: any ToolContext) -> Bool {
        drawing || draft.hasSegments ? shapes.write(draft, ctx) : shapes.remove(layer, ctx)
    }

    private func commit(_ g: Gesture, _ ctx: any ToolContext) {
        // Drawing uses the shape's color. Editing an outline doesn't.
        if startsContour(g.edit), g.draft.hasSegments, let shape = trackedLayer.flatMap(ctx.document.layer)?.shapeContent,
           let color = [shape.fill, shape.stroke].compactMap({ $0 }).first(where: { $0.a > 0 }) {
            ctx.commit(id.displayName, painting: .color(color))
        } else {
            ctx.commit(id.displayName)
        }
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        // A release is a finished edit.
        if isReleased { finishRelease(ctx); return }
        if transform != nil { endTransform(ctx); return }
        if magneticGesture != nil {
            magneticTrace.reset()
            magneticGesture = nil
        }
        gesture = nil
        cancelEdits(ctx)
        ctx.invalidateOverlay()
    }

    func cancelEdits(_ ctx: any ToolContext) {
        shapes.cancel(ctx)
        masks.cancel(ctx)
    }

    func deactivate(_ ctx: any ToolContext) {
        if transform != nil { commitTransform(ctx) }
        cancelPending(ctx)
        discardUnfinishedLayer(ctx)
        drawing = nil
        contourLayer = nil
        contourPath = nil
        pointer = nil
        hover = nil
        modifiers = []
    }

    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        if transform != nil { resolveTransform(removing: layers, ctx) } else { cancelPending(ctx) }
    }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
        if isReleased {
            pointer = event.location
            modifiers = event.modifiers
            return
        }
        discardIfStale(ctx)
        guard transform == nil else { return }
        if magneticGesture != nil {
            guard magneticTrace.matches(ctx) else { cancelPending(ctx); return }
            magneticTrace.mouseMoved(event, ctx)
            return
        }
        if id == .freeformPen, ctx.options.path.magnetic { return }
        sync(ctx)
        pointer = event.location
        modifiers = event.modifiers
        hover = trackedPath.flatMap { hit($0, at: event.location, ctx) }
        ctx.invalidateOverlay()
    }

    func mouseExited(_ ctx: any ToolContext) {
        pointer = nil
        hover = nil
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        discardIfStale(ctx)
        if let transform {
            self.modifiers = modifiers
            transform.modifiersChanged(modifiers, ctx)
            return
        }
        if magneticGesture != nil {
            guard magneticTrace.matches(ctx) else { cancelPending(ctx); return }
            magneticTrace.modifiersChanged(modifiers, ctx)
            return
        }
        self.modifiers = modifiers
        guard !isReleased else { return }
        hover = pointer.flatMap { point in trackedPath.flatMap { hit($0, at: point, ctx) } }
    }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        if transform != nil { return .move }
        let drawing = contour(ctx)
        return switch (effectiveID, hover) {
        case (.pen, .anchor(let index)) where index.subpath == drawing && index.anchor == 0
            && (trackedPath?.subpaths[index.subpath].anchors.count ?? 0) > 1:
            .penClose
        case (.pen, .anchor) where drawing == nil && ctx.options.path.autoAddDelete: .penDelete
        case (.pen, .segment) where drawing == nil && ctx.options.path.autoAddDelete: .penAdd
        case (.addAnchorPoint, _): .penAdd
        case (.deleteAnchorPoint, _): .penDelete
        case (.convertPoint, _): .convertPoint
        case (.directSelection, _): .directSelection
        case (.pathSelection, _): .arrow
        default: .pen
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        if let transform {
            if isCurrent(transform, ctx) { return transformOverlay(transform, ctx) }
            // SwiftUI may be updating the canvas, and the options bar observes the box, so the box closes once that is over.
            Task { [weak self, weak ctx] in if let ctx { self?.discardIfStale(ctx) } }
        }
        if let g = magneticGesture, magneticTrace.matches(ctx) {
            return [.pathGeometry(g.original, selected: [])] + magneticTrace.overlay()
        }
        if let g = gesture, g.revision == ctx.structureRevision {
            var items: [OverlayItem] = [.pathGeometry(g.draft, selected: g.selected)]
            if g.trace.count > 1 {
                let trace = CGMutablePath()
                trace.addLines(between: g.trace)
                items.append(.pathPreview(trace))
            }
            if let rect = g.marquee, case .marquee(_, let map) = g.edit {
                var inverse = map.inverted()
                items.append(.path(CGPath(rect: rect, transform: &inverse), .dashed))
            }
            return items
        }
        guard let path = target(ctx) else { return [] }
        let matches = tracks(path)
        var marks = matches ? selected : []
        if matches, effectiveID == .convertPoint, let anchor = hover?.anchor { marks.insert(anchor) }
        var items: [OverlayItem] = [.pathGeometry(path, selected: marks)]
        if matches, let s = contour(ctx), let last = path.subpaths[s].anchors.last,
           let pointer, effectiveID == id, id == .pen || id == .curvaturePen {
            let end = pathConstrained(pointer, from: last.point, modifiers: modifiers)
            let preview = CGMutablePath()
            preview.move(to: last.point)
            preview.addCurve(to: end, control1: last.outHandle, control2: end)
            items.append(.pathPreview(preview))
        }
        return items
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        if isReleased {
            if case .character = key { return false }
            finishRelease(ctx)
        }
        if key == .delete || key.nudgeDelta(modifiers: modifiers) != nil {
            SelectionTools.finishMatches(in: ctx)
        }
        discardIfStale(ctx)
        if transform != nil { return transformKey(key, ctx) }
        if magneticGesture != nil {
            switch key {
            case .return: finishMagnetic(closed: false, ctx)
            case .escape: cancelPending(ctx)
            case .delete:
                if magneticTrace.matches(ctx) {
                    magneticTrace.deleteAnchor(ctx)
                    if !magneticTrace.isActive { magneticGesture = nil }
                } else {
                    cancelPending(ctx)
                }
            default: return false
            }
            return true
        }
        sync(ctx)
        if key == .return || key == .escape {
            if hasPendingState { cancelPending(ctx); return true }
            guard ctx.document.shownPathID != nil else {
                guard drawing != nil || !selected.isEmpty else { return false }
                endContour()
                discardUnfinishedLayer(ctx)
                ctx.invalidateOverlay()
                return true
            }
            trackedPath = nil
            endContour()
            ctx.modifyWithoutHistory { $0.showPath(nil) }
            ctx.invalidateOverlay()
            return true
        }
        guard gesture == nil, var path = trackedPath else { return false }
        if let delta = key.nudgeDelta(modifiers: modifiers)?.cgPoint,
           id == .directSelection || id == .pathSelection {
            // Path Selection already records all anchors of each selected subpath.
            guard !selected.isEmpty else { return false }
            for index in selected { path.subpaths[index.subpath].anchors[index.anchor].translate(by: delta) }
            guard path != trackedPath else { return true }
            guard write(path, ctx) else { return true }
            hover = nil
            ctx.commit(id.displayName)
            ctx.invalidateOverlay()
            return true
        }
        guard key == .delete else { return false }
        if !selectedSubpaths.isEmpty, effectiveID == .pathSelection {
            for s in selectedSubpaths.sorted(by: >) { path.subpaths.remove(at: s) }
        } else if !selected.isEmpty {
            for i in selected.sorted(by: { ($0.subpath, $0.anchor) > ($1.subpath, $1.anchor) }) {
                path.subpaths[i.subpath].deleteAnchor(i.anchor)
            }
            path.subpaths.removeAll { $0.anchors.isEmpty }
        } else { return false }
        if let layer = trackedLayer, isUnfinished(layer, ctx) { discardUnfinishedLayer(ctx); return true }
        guard write(path, ctx) else { return true }
        endContour()
        hover = nil
        ctx.commit("Delete Path Components")
        ctx.invalidateOverlay()
        return true
    }

    // MARK: Contours

    /// The contours selected with the pointer up. A drag changes them once, on release.
    func selectedContours(_ ctx: any ToolContext) -> Set<Int> {
        guard !selectedSubpaths.isEmpty, let path = target(ctx), tracks(path) else { return [] }
        return selectedSubpaths
    }

    func setOperation(_ operation: PathOperation, _ ctx: any ToolContext) {
        sync(ctx)
        if let reason = PathTools.operationReason(in: ctx.document, selected: selectedSubpaths) { ctx.showMessage(reason); return }
        guard var path = trackedPath else { return }
        path.subpaths = path.subpaths.setting(operation, for: selectedSubpaths)
        guard path != trackedPath, write(path, ctx) else { return }
        ctx.commit("\(operation.title) Contours")
        ctx.invalidateOverlay()
    }

    /// Replaces the contours with the outline of the area they fill and selects it.
    func mergeContours(_ ctx: any ToolContext) {
        sync(ctx)
        if let reason = PathTools.contourReason(in: ctx.document) { ctx.showMessage(reason); return }
        guard var path = trackedPath, let contours = PathContours(in: ctx.document) else { return }
        let merged = merge.result(of: contours)
        guard case .contours(let outline) = merged else {
            if let reason = merged.reason { ctx.showMessage(reason) }
            return
        }
        if let layer = trackedLayer {
            guard let shape = shapes.outline(in: ctx.document), shape.layer == layer else { return }
            shapes.begin(shape, ctx)
            guard shapes.replaceOutline(with: outline, ctx) else { return }
        } else {
            path.subpaths = outline
            path.initialFill = nil
            guard write(path, ctx) else { return }
        }
        track(target(ctx), ctx)
        selectedSubpaths = Set(outline.indices)
        selected = Set(outline.indices.flatMap { s in
            outline[s].anchors.indices.map { PathAnchorIndex(subpath: s, anchor: $0) }
        })
        hover = nil
        ctx.commit("Merge Contours")
        ctx.invalidateOverlay()
    }

    /// Writes a key's or a command's edit to the tracked path, vector mask or shape. Returns false after saying why it can't.
    private func write(_ path: VectorPath, _ ctx: any ToolContext) -> Bool {
        if let layer = trackedLayer {
            if let reason = ShapeOutlineEditor.reason(editing: layer, in: ctx.document) { ctx.showMessage(reason); return false }
            guard let outline = shapes.outline(in: ctx.document) else { return false }
            shapes.begin(outline, ctx)
            guard writeShape(path, to: layer, drawing: false, ctx) else { return false }
            track(target(ctx), ctx)
        } else if ctx.document.isVectorMaskActive {
            guard masks.begin(ctx), masks.write(path, ctx) else { return false }
            track(target(ctx), ctx)
        } else {
            ctx.document.editPath(path)
            trackedPath = path
        }
        return true
    }
}
