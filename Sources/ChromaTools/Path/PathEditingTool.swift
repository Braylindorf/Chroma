import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class PathEditingTool: Tool {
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

    private struct Gesture {
        let revision: Int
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
    private var trackedPath: VectorPath?
    private var selected: Set<PathAnchorIndex> = []
    private var selectedSubpaths: Set<Int> = []
    private var drawing: Int?
    private var pointer: CGPoint?
    private var modifiers: ToolModifiers = []
    private var hover: PathHit?

    init(_ id: ToolID) { self.id = id }
    var hasPendingState: Bool { gesture != nil }

    private var effectiveID: ToolID {
        guard id == .pen else { return id }
        if modifiers.contains(.command) { return .directSelection }
        if modifiers.contains(.option) { return .convertPoint }
        return .pen
    }

    private func sync(_ ctx: any ToolContext) {
        guard trackedPath != ctx.document.activePath else { return }
        trackedPath = ctx.document.activePath
        drawing = nil
        selected = []
        selectedSubpaths = []
        hover = nil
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
        cancelPending(ctx)
        ctx.finishReleasedPaint()
        sync(ctx)
        modifiers = e.modifiers
        pointer = e.location
        let tool = effectiveID
        var path = ctx.document.activePath
        var target = path.flatMap { hit($0, at: e.location, ctx) }
        if target == nil, tool == .pathSelection || tool == .directSelection {
            var candidates = ctx.document.paths
            if let work = ctx.document.workPath { candidates.append(work) }
            for candidate in candidates.reversed() where candidate.id != path?.id {
                if let found = hit(candidate, at: e.location, ctx) {
                    path = candidate
                    target = found
                    break
                }
            }
        }

        if tool == .pen || tool == .curvaturePen || tool == .freeformPen {
            if path == nil { path = VectorPath(name: "Work Path") }
        }
        guard let path else { return }
        let extending = path == trackedPath ? drawing : nil
        let prior = path == trackedPath ? selected : []
        let priorSubpaths = path == trackedPath ? selectedSubpaths : []
        var marks = prior, subpaths = priorSubpaths
        let edit: Edit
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

        gesture = Gesture(revision: ctx.structureRevision, original: path, start: e.location, edit: edit,
                          draft: path, selected: marks, selectedSubpaths: subpaths, drawing: extending,
                          trace: tool == .freeformPen ? [e.location] : [])
        update(e, ctx)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        update(e, ctx)
        ctx.invalidateOverlay()
    }

    // All feedback belongs to the gesture. The document is written once on release.
    private func update(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let revision = gesture?.revision else { return }
        guard revision == ctx.structureRevision else { gesture = nil; return }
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
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        update(event, ctx)
        if let last = gesture?.trace.last, last != event.location {
            gesture?.trace.append(event.location)
        }
        commitPending(ctx)
    }

    func commitPending(_ ctx: any ToolContext) {
        guard var g = gesture else { return }
        gesture = nil
        guard g.revision == ctx.structureRevision else { ctx.invalidateOverlay(); return }
        if case .freeform = g.edit {
            guard g.trace.count > 1, let first = g.trace.first, let last = g.trace.last else {
                ctx.invalidateOverlay()
                return
            }
            let map = transform(ctx)
            let close = g.trace.count >= 4 && pathLength(first.applying(map) - last.applying(map)) < 6
            if close, first != last { g.trace.append(first) }
            let option = ctx.options.path.curveFit
            let tolerance = option.isFinite ? clamp(option, 0.2, 10) : 2
            var anchors = PathFit.fit(g.trace, tolerance: tolerance)
            let closed = close && anchors.count > 2
            if closed, let last = anchors.popLast() { anchors[0].inHandle = last.inHandle }
            g.draft.subpaths.append(Subpath(anchors: anchors, isClosed: closed))
            let sub = g.draft.subpaths.count - 1
            g.selected = Set(anchors.indices.map { PathAnchorIndex(subpath: sub, anchor: $0) })
            g.drawing = nil
        }
        let changed = g.draft != g.original
        if changed { ctx.document.editPath(g.draft) }
        else if ctx.document.activePathID != g.draft.id, ctx.document.path(g.draft.id) != nil {
            let id = g.draft.id
            ctx.modifyWithoutHistory { $0.activePathID = id }
        }
        trackedPath = ctx.document.activePath
        selected = g.selected
        selectedSubpaths = g.selectedSubpaths
        drawing = g.drawing
        hover = nil
        if changed { ctx.commit(id.displayName) }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard gesture != nil else { return }
        gesture = nil
        ctx.invalidateOverlay()
    }

    func deactivate(_ ctx: any ToolContext) {
        cancelPending(ctx)
        drawing = nil
        pointer = nil
        hover = nil
        modifiers = []
    }

    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) { cancelPending(ctx) }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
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
        self.modifiers = modifiers
        hover = pointer.flatMap { point in trackedPath.flatMap { hit($0, at: point, ctx) } }
    }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        switch (effectiveID, hover) {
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
        guard let path = ctx.document.activePath else { return [] }
        let matches = path == trackedPath
        var marks = matches ? selected : []
        if matches, effectiveID == .convertPoint, let anchor = hover?.anchor { marks.insert(anchor) }
        var items: [OverlayItem] = [.pathGeometry(path, selected: marks)]
        if matches, let s = drawing, let last = path.subpaths[s].anchors.last,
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
        sync(ctx)
        if key == .return || key == .escape {
            if hasPendingState { cancelPending(ctx); return true }
            guard ctx.document.activePathID != nil else { return false }
            trackedPath = nil
            drawing = nil
            selected = []
            selectedSubpaths = []
            ctx.modifyWithoutHistory { $0.activePathID = nil }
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
            ctx.document.editPath(path)
            trackedPath = path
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
        ctx.document.editPath(path)
        trackedPath = path
        drawing = nil
        selected = []
        selectedSubpaths = []
        hover = nil
        ctx.commit("Delete Path Components")
        ctx.invalidateOverlay()
        return true
    }
}
