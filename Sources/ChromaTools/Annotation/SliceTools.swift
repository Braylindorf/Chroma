import ChromaCore
import CoreGraphics
import Foundation
import Observation

/// Slice (C): drag to add a user slice on top of the others; Shift makes it square, Option draws it from the
/// center, and the options bar's Style fixes its ratio or size (Fixed Size places it with a click). Slices are
/// clipped to the canvas. One history step ("Slice Tool") per slice; the new slice becomes Slice Select's
/// selection.
@MainActor
final class SliceTool: Tool {
    let id = ToolID.slice

    private struct Gesture {
        let start: CGPoint
        let slice: UUID
        var added = false
    }
    private var gesture: Gesture?

    var hasPendingState: Bool { gesture != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if gesture != nil { commitPending(ctx) }
        gesture = Gesture(start: e.location, slice: UUID())
        if ctx.options.annotation.sliceStyle == .fixedSize { update(e, ctx) }
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) { update(e, ctx) }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard gesture != nil else { return }
        update(e, ctx)
        commitPending(ctx)
    }

    private func update(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var g = gesture else { return }
        let rect = Self.rect(from: g.start, to: e.location, modifiers: e.modifiers, options: ctx.options.annotation)
            .intersection(ctx.document.bounds)
        var slices = ctx.document.slices
        if let i = slices.firstIndex(where: { $0.id == g.slice }) {
            if rect.isEmpty { slices.remove(at: i) } else if slices[i].rect != rect { slices[i].rect = rect } else { return }
        } else if !rect.isEmpty {
            slices.append(Slice(id: g.slice, rect: rect))
            g.added = true
            gesture = g
        } else {
            return
        }
        ctx.document.slices = slices
        ctx.invalidateOverlay()
    }

    /// The slice a drag from `a` to `b` describes, before clipping to the canvas.
    static func rect(from a: CGPoint, to b: CGPoint, modifiers: ToolModifiers, options: AnnotationOptions) -> IntRect {
        let origin = CGPoint(x: a.x.rounded(), y: a.y.rounded())
        if options.sliceStyle == .fixedSize {
            let w = max(1, Int(options.sliceFixedWidth.rounded())), h = max(1, Int(options.sliceFixedHeight.rounded()))
            // The click sets the top-left corner; dragging moves the slice.
            let dx = (b.x - a.x).rounded(), dy = (b.y - a.y).rounded()
            return IntRect(x: Int(origin.x + dx), y: Int(origin.y + dy), width: w, height: h)
        }
        var dx = b.x.rounded() - origin.x, dy = b.y.rounded() - origin.y
        let ratio: Double? = options.sliceStyle == .fixedRatio
            ? max(options.sliceWidth, 0.001) / max(options.sliceHeight, 0.001)
            : modifiers.contains(.shift) ? 1 : nil
        if let ratio {
            // The larger extent decides; the other follows the ratio.
            let w = abs(dx), h = abs(dy)
            if w / ratio >= h { dy = (w / ratio).rounded() * (dy < 0 ? -1 : 1) } else { dx = (h * ratio).rounded() * (dx < 0 ? -1 : 1) }
        }
        let fromCenter = modifiers.contains(.option)
        let x0 = fromCenter ? origin.x - dx : origin.x, y0 = fromCenter ? origin.y - dy : origin.y
        let x1 = origin.x + dx, y1 = origin.y + dy
        return IntRect(x: Int(min(x0, x1)), y: Int(min(y0, y1)), width: Int(abs(x1 - x0)), height: Int(abs(y1 - y0)))
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard gesture != nil else { return false }
        switch key {
        case .escape: cancelPending(ctx); return true
        case .return: commitPending(ctx); return true
        default: return false
        }
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let g = gesture else { return }
        gesture = nil
        if ctx.document.slices.contains(where: { $0.id == g.slice }) {
            ctx.commit("Slice Tool")
            (ctx.tool(for: .sliceSelect) as? SliceSelectTool)?.selection.selectedID = g.slice
        }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard gesture != nil else { return }
        gesture = nil
        ctx.document.slices = ctx.committedDocument.slices
        ctx.invalidateOverlay()
    }
}

/// The slice Slice Select works on, read by the options bar. Changed by clicks and commands, never per event.
@MainActor
@Observable
public final class SliceSelection {
    public internal(set) var selectedID: UUID?
    /// Bumped by a double-click on a slice: the options bar focuses the slice's name field.
    public internal(set) var nameEditRequest = 0
    init() {}

    /// The selected slice if the document still has it.
    public func selected(in doc: Document) -> Slice? {
        selectedID.flatMap { id in doc.slices.first { $0.id == id } }
    }
}

/// Slice Select (C): a click selects the topmost slice under the pointer, dragging moves it (Shift keeps it on
/// one axis), its handles resize it, Delete removes it, the arrow keys nudge it (Shift: 10 px) and a
/// double-click edits its name in the options bar. Each change is one history step; selecting is not.
@MainActor
public final class SliceSelectTool: Tool {
    public let id = ToolID.sliceSelect
    public let selection = SliceSelection()

    private enum Drag { case move, resize(handle: Int) }
    private struct Gesture {
        let slice: UUID
        let drag: Drag
        let original: IntRect
        let start: CGPoint
    }
    private var gesture: Gesture?
    private var hover: Drag?

    public var hasPendingState: Bool { gesture != nil }

    public func cursor(_ ctx: any ToolContext) -> ToolCursor {
        switch gesture?.drag ?? hover {
        case .move: .move
        case .resize: .crosshair
        case nil: .arrow
        }
    }

    public func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let slice = selection.selected(in: ctx.document) else { return [] }
        let r = slice.rect.cgRect
        return [.rect(r, .accent), .handles(BoxHandles.points(Self.quad(r)))]
    }

    private static func quad(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
    }

    private func handle(at p: CGPoint, _ ctx: any ToolContext) -> Int? {
        guard let slice = selection.selected(in: ctx.document) else { return nil }
        let handles = BoxHandles.points(Self.quad(slice.rect.cgRect))
        return handles.indices.first { AnnotationTools.viewDistance(handles[$0], p, ctx) <= AnnotationTools.hitSlop }
    }

    public func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {
        if let h = handle(at: e.location, ctx) { hover = .resize(handle: h) }
        else { hover = ctx.document.slice(at: e.location) != nil ? .move : nil }
    }

    public func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if gesture != nil { commitPending(ctx) }
        if let h = handle(at: e.location, ctx), let slice = selection.selected(in: ctx.document) {
            gesture = Gesture(slice: slice.id, drag: .resize(handle: h), original: slice.rect, start: e.location)
            return
        }
        guard let hit = ctx.document.slice(at: e.location) else {
            select(nil, ctx)
            return
        }
        select(hit.id, ctx)
        if e.clickCount >= 2 {
            selection.nameEditRequest += 1
            return
        }
        gesture = Gesture(slice: hit.id, drag: .move, original: hit.rect, start: e.location)
    }

    public func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let g = gesture, let i = ctx.document.slices.firstIndex(where: { $0.id == g.slice }) else { return }
        let bounds = ctx.document.bounds
        var rect: IntRect
        switch g.drag {
        case .move:
            var dx = Int((e.location.x - g.start.x).rounded()), dy = Int((e.location.y - g.start.y).rounded())
            if e.modifiers.contains(.shift) { if abs(dx) >= abs(dy) { dy = 0 } else { dx = 0 } }
            // Slices stay on the canvas.
            dx = max(bounds.minX - g.original.minX, min(bounds.maxX - g.original.maxX, dx))
            dy = max(bounds.minY - g.original.minY, min(bounds.maxY - g.original.maxY, dy))
            rect = g.original.offset(by: IntPoint(x: dx, y: dy))
        case .resize(let handle):
            // The grabbed handle follows the pointer's movement, so a click without a drag changes nothing.
            let grabbed = BoxHandles.points(Self.quad(g.original.cgRect))[handle]
            let target = CGPoint(x: grabbed.x + e.location.x - g.start.x, y: grabbed.y + e.location.y - g.start.y)
            rect = Self.resized(g.original, handle: handle, to: target).intersection(bounds)
            if rect.isEmpty { return }
        }
        guard ctx.document.slices[i].rect != rect else { return }
        ctx.document.slices[i].rect = rect
        ctx.invalidateOverlay()
    }

    public func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard gesture != nil else { return }
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    /// `rect` with the edges `handle` controls moved to `p` (handles run clockwise from the top-left corner,
    /// alternating corners and edge midpoints). Never smaller than one pixel.
    static func resized(_ rect: IntRect, handle: Int, to p: CGPoint) -> IntRect {
        var minX = rect.minX, minY = rect.minY, maxX = rect.maxX, maxY = rect.maxY
        let x = Int(p.x.rounded()), y = Int(p.y.rounded())
        switch handle {
        case 0: minX = x; minY = y
        case 1: minY = y
        case 2: maxX = x; minY = y
        case 3: maxX = x
        case 4: maxX = x; maxY = y
        case 5: maxY = y
        case 6: minX = x; maxY = y
        default: minX = x
        }
        let x0 = min(minX, maxX), x1 = max(minX, maxX), y0 = min(minY, maxY), y1 = max(minY, maxY)
        return IntRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    public func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        if gesture != nil {
            switch key {
            case .escape: cancelPending(ctx); return true
            case .return: commitPending(ctx); return true
            default: return false
            }
        }
        if key == .delete || key.nudgeDelta(modifiers: modifiers) != nil {
            SelectionTools.finishMatches(in: ctx)
        }
        guard let slice = selection.selected(in: ctx.document) else { return false }
        let step = modifiers.contains(.shift) ? 10 : 1
        let delta: IntPoint
        switch key {
        case .delete:
            ctx.document.slices.removeAll { $0.id == slice.id }
            ctx.commit("Delete Slice")
            select(nil, ctx)
            return true
        case .escape:
            select(nil, ctx)
            return true
        case .left: delta = IntPoint(x: -step, y: 0)
        case .right: delta = IntPoint(x: step, y: 0)
        case .up: delta = IntPoint(x: 0, y: -step)
        case .down: delta = IntPoint(x: 0, y: step)
        default: return false
        }
        let bounds = ctx.document.bounds
        let dx = max(bounds.minX - slice.rect.minX, min(bounds.maxX - slice.rect.maxX, delta.x))
        let dy = max(bounds.minY - slice.rect.minY, min(bounds.maxY - slice.rect.maxY, delta.y))
        guard dx != 0 || dy != 0, let i = ctx.document.slices.firstIndex(where: { $0.id == slice.id }) else { return true }
        ctx.document.slices[i].rect = slice.rect.offset(by: IntPoint(x: dx, y: dy))
        ctx.commit("Move Slice")
        ctx.invalidateOverlay()
        return true
    }

    public func commitPending(_ ctx: any ToolContext) {
        guard let g = gesture else { return }
        gesture = nil
        let now = ctx.document.slices.first { $0.id == g.slice }?.rect
        if let now, now != g.original {
            if case .move = g.drag { ctx.commit("Move Slice") } else { ctx.commit("Resize Slice") }
        }
        ctx.invalidateOverlay()
    }

    public func cancelPending(_ ctx: any ToolContext) {
        guard gesture != nil else { return }
        gesture = nil
        ctx.document.slices = ctx.committedDocument.slices
        ctx.invalidateOverlay()
    }

    /// Changes the selected slice (no history step).
    public func select(_ id: UUID?, _ ctx: any ToolContext) {
        guard selection.selectedID != id else { return }
        selection.selectedID = id
        ctx.invalidateOverlay()
    }
}
