import ChromaCore
import CoreGraphics

@MainActor
final class ArtboardTool: Tool {
    let id: ToolID = .artboard

    private enum Action {
        case create
        case move(LayerID, IntRect)
        case resize(LayerID, IntRect, handle: Int)
    }

    private struct Gesture {
        let action: Action
        let start: CGPoint
        let base: Document
        let revision: Int
        var rect: IntRect?
    }

    private var gesture: Gesture?
    private var hover: ToolCursor = .crosshair
    var hasPendingState: Bool { gesture != nil }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        cancelPending(ctx)
        guard ctx.document.colorMode != .cmyk else {
            ctx.showMessage("Artboards require an RGB-backed document.")
            return
        }
        let action: Action
        if let (layer, rect, index) = handle(at: e.location, ctx) {
            action = .resize(layer.id, rect, handle: index)
        } else if let layer = hit(e.pixel, in: ctx.document), let board = layer.artboard {
            if ctx.document.activeLayerID != layer.id {
                ctx.modifyWithoutHistory { $0.setActiveLayer(layer.id) }
            }
            guard !layer.locks.contains(.position) else {
                ctx.showMessage("The artboard position is locked.")
                ctx.invalidateOverlay()
                return
            }
            action = .move(layer.id, board.rect)
        } else {
            guard ctx.document.bounds.contains(e.pixel) else { return }
            action = .create
        }
        gesture = Gesture(action: action, start: e.location, base: ctx.document, revision: ctx.structureRevision)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var drag = current(ctx) else { return }
        let bounds = drag.base.bounds
        let travel = e.location - drag.start
        var delta = IntPoint(x: Int(travel.x.rounded()), y: Int(travel.y.rounded()))
        let rect: IntRect
        switch drag.action {
        case .create:
            let origin = drag.start.intPoint
            var target = IntPoint(x: clamp(e.pixel.x, bounds.minX, bounds.maxX),
                                  y: clamp(e.pixel.y, bounds.minY, bounds.maxY))
            if e.modifiers.contains(.shift) {
                let side = min(abs(target.x - origin.x), abs(target.y - origin.y))
                target = IntPoint(x: origin.x + (target.x < origin.x ? -side : side),
                                  y: origin.y + (target.y < origin.y ? -side : side))
            }
            rect = IntRect(x: min(origin.x, target.x), y: min(origin.y, target.y),
                           width: abs(origin.x - target.x), height: abs(origin.y - target.y))
        case .move(_, let original):
            if e.modifiers.contains(.shift) {
                if abs(delta.x) >= abs(delta.y) { delta.y = 0 } else { delta.x = 0 }
            }
            rect = original.offset(by: ArtboardTools.travel(delta, for: original, in: bounds))
        case .resize(_, let original, let index):
            guard delta != .zero || drag.rect != nil else { return }
            let point = Self.handles(original)[index] + delta.cgPoint
            let resized = SliceSelectTool.resized(original, handle: index, to: point)
            rect = resized.intersection(bounds)
            guard !rect.isEmpty else { return }
        }
        guard rect != drag.rect else { return }
        if drag.rect == nil {
            switch drag.action {
            case .move(_, let original), .resize(_, let original, _):
                guard original != rect else { return }
            case .create:
                guard !rect.isEmpty else { return }
            }
        }
        drag.rect = rect
        gesture = drag
        switch drag.action {
        case .create: break
        case .move(let id, let original):
            var document = drag.base
            document.updateLayer(id) { ArtboardTools.translate(&$0, by: rect.origin - original.origin) }
            ctx.document = document
            ctx.invalidate(nil)
        case .resize(let id, _, _):
            ctx.document.updateLayer(id) { $0.artboard?.rect = rect }
            ctx.invalidate(nil)
        }
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        mouseDragged(e, ctx)
        commitPending(ctx)
    }

    func commitPending(_ ctx: any ToolContext) {
        let drag = current(ctx)
        gesture = nil
        if let drag, let rect = drag.rect, !rect.isEmpty {
            switch drag.action {
            case .create:
                let background = ArtboardTools.backgroundFromInterface(ctx.options.artboard.background, in: ctx.document)
                ArtboardTools.insert(in: &ctx.document, rect: rect, background: background, adoptingSelection: true)
                ctx.commit("New Artboard")
                ctx.invalidate(nil)
            case .move(_, let original) where rect != original: ctx.commit("Move Artboard")
            case .resize(_, let original, _) where rect != original: ctx.commit("Resize Artboard")
            default: break
            }
        }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let drag = current(ctx) else { return }
        gesture = nil
        switch drag.action {
        case .create: break
        default: if drag.rect != nil { ctx.revert() }
        }
        ctx.invalidateOverlay()
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .escape: cancelPending(ctx); return true
        case .return: commitPending(ctx); return true
        default: return false
        }
    }

    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) { cancelPending(ctx) }
    func deactivate(_ ctx: any ToolContext) { cancelPending(ctx) }

    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {
        if handle(at: e.location, ctx) != nil { hover = .crosshair }
        else if let layer = hit(e.pixel, in: ctx.document) { hover = layer.locks.contains(.position) ? .notAllowed : .move }
        else { hover = .crosshair }
    }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        switch gesture?.action {
        case .move: .move
        case .resize, .create: .crosshair
        case nil: hover
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        if let drag = current(ctx), case .create = drag.action, let rect = drag.rect {
            return rect.isEmpty ? [] : [.rect(rect.cgRect, .accent)]
        }
        guard let layer = ArtboardTools.active(in: ctx.document), layer.isVisible, let rect = layer.artboard?.rect,
              rect.intersects(ctx.document.bounds) else { return [] }
        let items: [OverlayItem] = [.rect(rect.cgRect, .accent)]
        return layer.locks.contains(.position) ? items : items + [.handles(Self.handles(rect))]
    }

    private func current(_ ctx: any ToolContext) -> Gesture? {
        guard let gesture else { return nil }
        if gesture.revision != ctx.structureRevision {
            self.gesture = nil
            return nil
        }
        return gesture
    }

    private func hit(_ point: IntPoint, in document: Document) -> Layer? {
        guard document.bounds.contains(point) else { return nil }
        return document.layers.last { $0.isVisible && $0.artboard?.rect.contains(point) == true }
    }

    private func handle(at point: CGPoint, _ ctx: any ToolContext) -> (Layer, IntRect, Int)? {
        guard let layer = ArtboardTools.active(in: ctx.document), layer.isVisible, !layer.locks.contains(.position),
              let rect = layer.artboard?.rect, rect.intersects(ctx.document.bounds),
              let index = BoxHandles.hit(point, among: Self.handles(rect), zoom: ctx.viewport.zoom) else { return nil }
        return (layer, rect, index)
    }

    private static func handles(_ rect: IntRect) -> [CGPoint] { BoxHandles.points(rect.cgRect.corners) }
}
