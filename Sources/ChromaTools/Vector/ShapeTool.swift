// Rectangle, Ellipse, Polygon and Line tools: drag to draw a new shape layer.
import ChromaCore
import CoreGraphics
import Foundation

@MainActor
public final class ShapeTool: Tool, SnapFeedbackProviding {
    public let id: ToolID

    private var start: CGPoint?
    private var current: CGPoint = .zero
    private var modifiers: ToolModifiers = []
    private var layerID: LayerID?
    private var lastBounds: IntRect?
    private var snapper: Snapper?
    public private(set) var snapFeedback: SnapFeedback?
    private let preview = ShapePreviewRenderer()
    private var requested: ShapeContent?
    private var requestRevision = 0
    private var finishing = false
    /// The shape whose pixels the layer holds (the vector content runs ahead of it while a preview renders).
    private var renderedShape: ShapeContent?
    /// The context of the gesture, for delivering previews.
    private weak var gestureContext: (any ToolContext)?

    public init(id: ToolID) {
        precondition([.rectangle, .ellipse, .polygon, .line].contains(id), "ShapeTool can't be \(id)")
        self.id = id
    }

    public var hasPendingState: Bool { start != nil }
    public func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    /// Layer-name prefix ("Rectangle 1") and history name.
    var kindName: String {
        switch id {
        case .ellipse: "Ellipse"
        case .polygon: "Polygon"
        case .line: "Line"
        default: "Rectangle"
        }
    }

    // MARK: Events

    public func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        if hasPendingState { commitPending(ctx) }
        snapper = ctx.makeSnapper()
        snapFeedback = nil
        start = snap(e, ctx)
        current = start ?? e.location
        modifiers = e.modifiers
        layerID = nil
        lastBounds = nil
        renderedShape = nil
        gestureContext = ctx
    }

    public func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard start != nil, !finishing else { return }
        current = snap(e, ctx)
        modifiers = e.modifiers
        snapFeedback = snapper?.feedback(forPoint: current)
        update(ctx)
    }

    public func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard start != nil, !finishing else { return }
        current = snap(e, ctx)
        modifiers = e.modifiers
        update(ctx)
        if let shape = requested, shape != renderedShape, ctx.supportsDeferredBrushCommit, preview.hasPendingResult,
           let bounds = ShapeRenderer.inkBounds(of: shape), bounds.width * bounds.height > 65_536 {
            finishing = true
            snapper = nil
            snapFeedback = nil
            ctx.invalidateOverlay()
        } else {
            commitPending(ctx)
        }
    }

    public func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard start != nil, !finishing else { return }
        self.modifiers = modifiers
        update(ctx)
    }

    public func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, start != nil else { return false }
        cancelPending(ctx)
        return true
    }

    public func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if finishing || includeInProgress { commitPending(ctx) }
    }

    public func commitPending(_ ctx: any ToolContext) {
        guard start != nil else { return }
        if finishing {
            preview.finishLatest()
            // If no delivery settled the release, finish the matching geometry below.
            guard finishing else { return }
        }
        guard let id = layerID, let shape = ctx.document.layer(id)?.shapeContent else { reset(ctx); return }
        // After a collapse the layer still holds the last nonempty geometry.
        guard requested != nil else { cancelPending(ctx); return }
        guard shape == requested else { reset(ctx); return }
        renderFinal(id, ctx)
        finish(shape, ctx)
    }

    private func finish(_ shape: ShapeContent, _ ctx: any ToolContext) {
        reset(ctx)
        if let color = shape.fill ?? shape.stroke {
            ctx.commit("\(kindName) Tool", painting: .color(color))
        } else {
            ctx.commit("\(kindName) Tool")
        }
    }

    public func cancelPending(_ ctx: any ToolContext) {
        guard start != nil else { return }
        if finishing { commitPending(ctx); return }
        if let id = layerID {
            ctx.revert()
            // Changes recorded without history mid-drag (selecting a layer) fold the preview layer into the
            // committed document, where `revert` can't remove it.
            if ctx.document.layer(id) != nil {
                ctx.modifyWithoutHistory { $0.removeLayer(id) }
                ctx.invalidate(nil)
            }
        }
        reset(ctx)
    }

    public func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard !finishing, let s = start, let shape = currentShape(from: s, ctx) else { return [] }
        var items: [OverlayItem] = [.path(ShapeRenderer.path(of: shape), .solid)]
        if id == .line {
            let a = shape.rect.origin, b = CGPoint(x: a.x + shape.rect.width, y: a.y + shape.rect.height)
            let deg = (atan2(-(b.y - a.y), b.x - a.x) * 180 / .pi).rounded()
            items.append(.label("L: \(Int((b - a).length.rounded())) px  \(Int(deg))°", at: b))
        } else {
            let r = shape.rect.standardized
            items.append(.label("W: \(Int(r.width.rounded())) px  H: \(Int(r.height.rounded())) px", at: CGPoint(x: r.maxX, y: r.maxY)))
        }
        return items
    }

    // MARK: Building

    private func reset(_ ctx: any ToolContext) {
        preview.cancel()
        start = nil
        requested = nil
        finishing = false
        layerID = nil
        lastBounds = nil
        renderedShape = nil
        gestureContext = nil
        snapper = nil
        snapFeedback = nil
        ctx.invalidateOverlay()
    }

    /// The pointer pulled onto snap targets (guides, edges, other layers), then onto the pixel grid.
    private func snap(_ e: ToolEvent, _ ctx: any ToolContext) -> CGPoint {
        var p = e.location
        if let snapper, !e.modifiers.disablesSnapping { p = snapper.snap(p, zoom: ctx.viewport.zoom) }
        return snap(p, ctx)
    }

    /// Shapes snap to whole pixels; odd-width lines snap to pixel centers so they stay crisp.
    private func snap(_ p: CGPoint, _ ctx: any ToolContext) -> CGPoint {
        if id == .line {
            let odd = Int(ctx.options.vector.lineWeight.rounded()) % 2 == 1
            let off: CGFloat = odd ? 0.5 : 0
            return CGPoint(x: (p.x - off).rounded() + off, y: (p.y - off).rounded() + off)
        }
        return CGPoint(x: p.x.rounded(), y: p.y.rounded())
    }

    func currentShape(from s: CGPoint, _ ctx: any ToolContext) -> ShapeContent? {
        let constrain = modifiers.contains(.shift), fromCenter = modifiers.contains(.option)
        let o = ctx.options.vector
        if id == .line {
            let fill = o.fillColor.map { ctx.document.grayCodeFromInterface($0) } ?? ctx.foregroundColor
            let stroke = ctx.document.grayCodeFromInterface(o.strokeColor)
            let seg = Self.lineSegment(from: s, to: current, constrain: constrain, fromCenter: fromCenter)
            guard (seg.1 - seg.0).length >= 1 else { return nil }
            let color = o.strokeEnabled ? stroke : fill
            var shape = ShapeContent(kind: .line(arrowStart: o.arrowStart, arrowEnd: o.arrowEnd),
                                     rect: CGRect(origin: seg.0, size: CGSize(width: seg.1.x - seg.0.x, height: seg.1.y - seg.0.y)),
                                     fill: nil, stroke: color, strokeWidth: max(o.lineWeight, 0.5))
            shape.antialiased = o.shapeAntialiased
            return shape
        }
        let rect = Self.dragRect(from: s, to: current, constrain: constrain, fromCenter: fromCenter)
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let kind: ShapeKind = switch id {
        case .ellipse: .ellipse
        case .polygon: .polygon(sides: o.polygonSides, starInset: o.starInset)
        default: .rectangle(cornerRadius: o.cornerRadius)
        }
        return o.styledShape(kind, rect: rect, document: ctx.document, foreground: ctx.foregroundColor)
    }

    /// Updates the in-progress shape (creating its layer on the first real drag). The layer's vector content
    /// follows every event; its pixels are rendered off the main thread and land when ready.
    private func update(_ ctx: any ToolContext) {
        guard let s = start else { return }
        defer { ctx.invalidateOverlay() }
        if let id = layerID, ctx.document.layer(id)?.shapeContent == nil {
            // Undo, delete or another command removed the preview layer mid-drag: the gesture is over.
            reset(ctx)
            return
        }
        guard let shape = currentShape(from: s, ctx) else {
            // Collapsed back to nothing: keep the layer but show nothing.
            if let id = layerID {
                preview.cancel()
                requested = nil
                let raster = ctx.document.makeRaster()
                ctx.document.updateLayer(id) { $0.content = .shape($0.shapeContent ?? Self.empty, rendered: raster) }
                renderedShape = nil
                if let old = lastBounds { ctx.invalidate(old) }
                lastBounds = nil
            }
            return
        }
        if let id = layerID {
            // Group disclosure can advance the revision without ending a live drag.
            guard requested != shape || requestRevision != ctx.structureRevision else { return }
            ctx.document.updateLayer(id) { layer in
                if case .shape(_, let raster) = layer.content { layer.content = .shape(shape, rendered: raster) }
            }
        } else {
            let layer = Layer(name: ctx.document.nextLayerName(prefix: kindName), content: .shape(shape, rendered: ctx.document.makeRaster()))
            ctx.document.insertNewContent(layer, above: ctx.document.activeLayerID)
            ctx.document.setActiveLayer(layer.id)
            layerID = layer.id
        }
        requested = shape
        requestRevision = ctx.structureRevision
        preview.submit(shape, colorSpace: ctx.document.colorSpace, format: ctx.document.pixelFormat) { [weak self, requestRevision] in
            self?.deliver($0, revision: requestRevision)
        }
    }

    /// Puts a finished preview into the layer. The pointer may have moved on, so the pixels can be a little behind the
    /// shape until the last one lands.
    private func deliver(_ result: ShapePreviewRenderer.Result, revision: Int) {
        guard preview.isLive(result.generation), let ctx = gestureContext, let id = layerID, let shape = requested else { return }
        guard revision == requestRevision, !finishing || result.shape == shape else { return }
        guard ctx.structureRevision == revision, ctx.document.pixelFormat == result.raster.surface.format,
              ctx.document.layer(id)?.shapeContent == shape else {
            if finishing { reset(ctx) }
            return
        }
        ctx.document.updateLayer(id) { $0.content = .shape(shape, rendered: result.raster) }
        renderedShape = result.shape
        let dirty = lastBounds.union(result.bounds)
        lastBounds = result.bounds
        if finishing { finish(shape, ctx) }
        if let dirty { ctx.invalidate(dirty) }
    }

    /// Renders the final shape now unless the last preview already shows it.
    private func renderFinal(_ id: LayerID, _ ctx: any ToolContext) {
        preview.cancel()
        guard let shape = ctx.document.layer(id)?.shapeContent, shape != renderedShape else { return }
        let raster = ShapeRenderer.render(shape, colorSpace: ctx.document.colorSpace, format: ctx.document.pixelFormat)
        ctx.document.updateLayer(id) { $0.content = .shape(shape, rendered: raster) }
        renderedShape = shape
        let bounds = raster.contentBounds()
        if let dirty = lastBounds.union(bounds) { ctx.invalidate(dirty) }
        lastBounds = bounds
    }

    private static let empty = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: .zero, fill: nil)

    // MARK: Geometry (pure, tested)

    /// The rectangle for a drag. Shift makes it square, Option draws from `a` as the center.
    public static func dragRect(from a: CGPoint, to b: CGPoint, constrain: Bool, fromCenter: Bool) -> CGRect {
        var dx = b.x - a.x, dy = b.y - a.y
        if constrain {
            let side = max(abs(dx), abs(dy))
            dx = dx < 0 ? -side : side
            dy = dy < 0 ? -side : side
        }
        if fromCenter {
            return CGRect(x: a.x - abs(dx), y: a.y - abs(dy), width: abs(dx) * 2, height: abs(dy) * 2)
        }
        return CGRect(x: min(a.x, a.x + dx), y: min(a.y, a.y + dy), width: abs(dx), height: abs(dy))
    }

    /// The segment for a line drag. Shift snaps the angle to 45° steps; Option mirrors about `a`.
    public static func lineSegment(from a: CGPoint, to b: CGPoint, constrain: Bool, fromCenter: Bool) -> (CGPoint, CGPoint) {
        var end = b
        if constrain {
            let v = b - a
            let step = CGFloat.pi / 4
            let angle = (atan2(v.y, v.x) / step).rounded() * step
            // Keep exact axis-aligned results (no 1e-16 drift) for clean pixels.
            let cx = abs(cos(angle)) < 1e-9 ? 0 : cos(angle), sy = abs(sin(angle)) < 1e-9 ? 0 : sin(angle)
            let isDiagonal = cx != 0 && sy != 0
            // Diagonals keep the larger leg; axis lines keep the projection onto the axis.
            let d = isDiagonal ? max(abs(v.x), abs(v.y)) : v.x * cx + v.y * sy
            end = isDiagonal ? CGPoint(x: a.x + (cx < 0 ? -d : d), y: a.y + (sy < 0 ? -d : d))
                             : CGPoint(x: a.x + cx * d, y: a.y + sy * d)
        }
        let start = fromCenter ? CGPoint(x: 2 * a.x - end.x, y: 2 * a.y - end.y) : a
        return (start, end)
    }
}

extension Layer {
    var shapeContent: ShapeContent? { if case .shape(let s, _) = content { s } else { nil } }
}
