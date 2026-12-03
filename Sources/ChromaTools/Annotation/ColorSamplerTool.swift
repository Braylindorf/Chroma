import ChromaCore
import CoreGraphics
import Foundation

/// Color Sampler (I): a click places a numbered sampler (up to `ColorSampler.limit`); dragging a sampler moves
/// it and dragging it off the canvas deletes it; Option-click deletes one. Each add, move or delete is one
/// history step. The canvas draws the samplers and the Info panel reads them out.
@MainActor
final class ColorSamplerTool: Tool {
    let id = ToolID.colorSampler

    private struct Gesture {
        let sampler: UUID
        /// The sampler was placed by this gesture (otherwise it is being moved).
        let isNew: Bool
        let original: ColorSampler?
        let start: CGPoint
        var moved = false
    }

    private var gesture: Gesture?
    private var hovering = false

    var hasPendingState: Bool { gesture != nil }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        gesture != nil || hovering ? .move : .crosshair
    }

    /// The sampler under a document point (the most recently placed wins), within the hit slop on screen.
    static func sampler(at point: CGPoint, in doc: Document, _ ctx: any ToolContext) -> ColorSampler? {
        doc.colorSamplers.last { AnnotationTools.viewDistance($0.location, point, ctx) <= AnnotationTools.hitSlop }
    }

    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {
        hovering = Self.sampler(at: e.location, in: ctx.document, ctx) != nil
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if gesture != nil { commitPending(ctx) }
        let doc = ctx.document
        let hit = Self.sampler(at: e.location, in: doc, ctx)
        if e.modifiers.contains(.option) {
            guard let hit else { return }
            ctx.document.colorSamplers.removeAll { $0.id == hit.id }
            ctx.commit("Delete Color Sampler")
            ctx.invalidateOverlay()
            return
        }
        if let hit {
            gesture = Gesture(sampler: hit.id, isNew: false, original: hit, start: e.location)
            return
        }
        guard doc.bounds.cgRect.contains(e.location) else { return }
        guard doc.colorSamplers.count < ColorSampler.limit else {
            ctx.showMessage("A document can have \(ColorSampler.limit) color samplers. Option-click one to delete it.")
            return
        }
        let sampler = ColorSampler(at: ColorSampler.snapped(e.location))
        ctx.document.colorSamplers.append(sampler)
        gesture = Gesture(sampler: sampler.id, isNew: true, original: nil, start: e.location, moved: true)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var g = gesture else { return }
        if !g.moved, AnnotationTools.viewDistance(g.start, e.location, ctx) < 2 { return }
        g.moved = true
        gesture = g
        place(g, at: e.location, ctx)
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard gesture != nil else { return }
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    /// Moves the gesture's sampler to a document point; off the canvas it is taken out of the document.
    private func place(_ g: Gesture, at point: CGPoint, _ ctx: any ToolContext) {
        let inside = ctx.document.bounds.cgRect.contains(point)
        var samplers = ctx.document.colorSamplers
        let index = samplers.firstIndex { $0.id == g.sampler }
        let position = ColorSampler.snapped(point)
        switch (index, inside) {
        case (let i?, true):
            guard samplers[i].location != position else { return }
            samplers[i].x = position.x
            samplers[i].y = position.y
        case (let i?, false):
            samplers.remove(at: i)
        case (nil, true):
            // Dragged back onto the canvas: it returns to its place in the numbering.
            let restored = ColorSampler(id: g.sampler, at: position)
            let slot = g.original.flatMap { o in ctx.committedDocument.colorSamplers.firstIndex { $0.id == o.id } }
            samplers.insert(restored, at: min(slot ?? samplers.count, samplers.count))
        case (nil, false):
            return
        }
        ctx.document.colorSamplers = samplers
        ctx.invalidateOverlay()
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
        let now = ctx.document.colorSamplers.first { $0.id == g.sampler }
        let name: String?
        switch (g.isNew, now) {
        case (true, .some): name = "Color Sampler"
        case (true, nil): name = nil
        case (false, nil): name = "Delete Color Sampler"
        case (false, .some(let s)): name = s == g.original ? nil : "Move Color Sampler"
        }
        if let name { ctx.commit(name) } else if ctx.document.colorSamplers != ctx.committedDocument.colorSamplers {
            // A sampler placed and dragged off again leaves the document as it was.
            ctx.document.colorSamplers = ctx.committedDocument.colorSamplers
        }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard gesture != nil else { return }
        gesture = nil
        ctx.document.colorSamplers = ctx.committedDocument.colorSamplers
        ctx.invalidateOverlay()
    }
}
