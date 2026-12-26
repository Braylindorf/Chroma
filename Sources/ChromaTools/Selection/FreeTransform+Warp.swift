import ChromaCore
import CoreGraphics
import simd

/// The grid of Warp: its handles, the surface between them, its presets and their numbers.
extension FreeTransform {
    struct Bending {
        enum Grab {
            /// A point of the patch. A corner takes the points beside it along.
            case handle(Int)
            /// The surface itself, at a place on it.
            case surface(SIMD2<Double>)
        }
        let grab: Grab
        let from: CGPoint
        let start: WarpPatch
        let grid: WarpSurface
        var lastEvent: ToolEvent?
        var lastShown = -Double.infinity
    }

    private var visibleGrid: WarpSurface? { displayedGrid ?? grid }

    func pressGrid(_ point: CGPoint, zoom: Double, snapper: Snapper?) {
        self.snapper = snapper
        snapFeedback = nil
        guard let visible = visibleGrid, let grid else { return }
        let near = zip(WarpPatch.corners + WarpPatch.edges, visible.handles).map { (index: $0, distance: $1.distance(to: point) * zoom) }
            .min { $0.distance < $1.distance }
        let grab: Bending.Grab
        if let near, near.distance <= 8 {
            grab = .handle(near.index)
        } else if let place = visible.locate(point) {
            grab = .surface(place)
        } else {
            return
        }
        bending = Bending(grab: grab, from: point, start: warp.patch, grid: grid)
    }

    func dragGrid(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let drag = bending, let mapping = ImageMapping(source: source, quad: quad) else { return }
        bending?.lastEvent = event
        var delta = event.location - drag.from
        guard delta != .zero || warp.patch != drag.start else { return }
        /// How far a point of the patch goes when it moves by `delta` in the document.
        func move(_ point: SIMD2<Double>) -> SIMD2<Double> {
            let size = SIMD2(Double(source.width), Double(source.height))
            let a = mapping.sourcePoint(point.x, point.y)
            let b = mapping.sourcePoint(point.x + delta.x, point.y + delta.y)
            return SIMD2(b.x - a.x, b.y - a.y) / size
        }
        var patch = drag.start
        switch drag.grab {
        case .handle(let index):
            let points = drag.grid.controls, at = CGPoint(x: points[index].x, y: points[index].y)
            if let snapper, !event.modifiers.disablesSnapping {
                delta = snapper.snap(at + delta, zoom: ctx.viewport.zoom) - at
            }
            for point in [index] + WarpPatch.neighbors(ofCorner: index) { patch.points[point] += move(points[point]) }
            let feedback = snapper?.feedback(forPoint: at + delta)
            if feedback != snapFeedback {
                snapFeedback = feedback
                ctx.invalidateOverlay()
            }
        case .surface(let place):
            patch.moveSurface(at: place, by: move(drag.grid.point(place)))
        }
        _ = show(quad, Warp(dragged: patch), in: ctx)
        if let last = bending?.lastShown, event.timestamp - last >= 1.0 / 30 {
            bending?.lastShown = event.timestamp
            showNumbers()
        }
    }

    func releaseGrid() {
        guard bending != nil else { return }
        bending = nil
        snapper = nil
        snapFeedback = nil
        showNumbers()
    }

    /// False when the box can't be bent that way.
    @discardableResult
    func setWarp(_ next: Warp, in ctx: any ToolContext) -> Bool {
        endDrag()
        let taken = show(quad, next, in: ctx) || next == warp
        if !taken, let mapping = ImageMapping(source: source, quad: quad),
           WarpSurface(next.patch, over: source, through: mapping.forward) != nil {
            ctx.showMessage(TransformRefusal.rasterOrMaskLimit.reason)
        }
        showNumbers()
        ctx.invalidateOverlay()
        return taken
    }

    func gridOverlay() -> [OverlayItem]? {
        guard let grid = visibleGrid else { return nil }
        let lines = CGMutablePath()
        for line in grid.lines { lines.addLines(between: line) }
        return [.path(lines, .solid), .handles(grid.handles)]
    }
}
