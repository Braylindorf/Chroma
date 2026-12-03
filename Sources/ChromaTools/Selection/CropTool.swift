import ChromaCore
import CoreGraphics
import Foundation

@MainActor
final class CropTool: Tool, SnapFeedbackProviding {
    let id = ToolID.crop

    private struct Frame: Equatable {
        var center: CGPoint
        var size: CGSize
        var angle: Double = 0

        var localRect: CGRect {
            CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        }
        var corners: [CGPoint] { localRect.corners.map { center + rotate($0, by: angle) } }
    }

    private enum Manipulation { case move, rotate, handle(Int) }
    private struct Drag {
        var start: CGPoint
        var frame: Frame
        var mode: Manipulation
        var canvas: IntSize
    }

    private var frame: Frame?
    /// Canvas size the pending frame was drawn on. A canvas size change, rotation, crop or undo to another
    /// size makes the frame meaningless; it is dropped instead of cropping the new canvas with old coordinates.
    private var frameCanvas: IntSize?
    private var ratio: CropRatio?
    private var drag: Drag?
    private var snapper: Snapper?
    private(set) var snapFeedback: SnapFeedback?
    private var lastEvent: ToolEvent?

    var hasPendingState: Bool { frame != nil || drag != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func activate(_ ctx: any ToolContext) {
        frame = nil
        ratio = nil
        drag = nil
    }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        let current = displayedFrame(ctx)
        let mode: Manipulation
        if let handle = BoxHandles.hit(e.location, among: BoxHandles.points(current.corners), zoom: ctx.viewport.zoom) {
            mode = .handle(handle)
        } else {
            mode = closedPath(current.corners).contains(e.location) ? .move : .rotate
        }
        if case .rotate = mode, let reason = InkOperation.rotate.reason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
            ctx.showMessage(reason)
            return
        }
        ratio = ctx.options.selection.cropRatio
        drag = Drag(start: e.location, frame: current, mode: mode, canvas: ctx.document.size)
        snapper = ctx.makeSnapper()
        snapFeedback = nil
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        guard let drag else { return }
        lastEvent = e
        var delta = e.location - drag.start
        var next = drag.frame
        let zoom = ctx.viewport.zoom
        let snapping = snapper != nil && !e.modifiers.disablesSnapping
        var feedback: SnapFeedback?
        switch drag.mode {
        case .move:
            next.center = next.center + delta
            if let snapper {
                if snapping { next.center = next.center + snapper.offset(for: boundingRect(next.corners), zoom: zoom) }
                feedback = snapper.feedback(for: boundingRect(next.corners))
            }
        case .rotate:
            let from = drag.start - next.center, to = e.location - next.center
            guard from.length > 0.001, to.length > 0.001 else { return }
            next.angle += atan2(to.y, to.x) - atan2(from.y, from.x)
            if e.modifiers.contains(.shift) {
                let step = Double.pi / 12
                next.angle = (next.angle / step).rounded() * step
            }
            next.angle = atan2(sin(next.angle), cos(next.angle))
        case .handle(let index):
            if let snapper, snapping {
                // Corners snap on both axes; edge handles along the axis they move (unrotated crops).
                let handle = BoxHandles.points(drag.frame.corners)[index]
                let unrotated = abs(sin(drag.frame.angle)) < 1e-6
                let corner = index.isMultiple(of: 2), horizontalEdge = index == 1 || index == 5
                let target = snapper.snap(handle + delta, zoom: zoom,
                                          x: corner || (unrotated && !horizontalEdge), y: corner || (unrotated && horizontalEdge))
                delta = target - handle
            }
            next = resize(drag.frame, index: index, delta: delta,
                          ratio: aspectRatio(ctx.options.selection.cropRatio, size: ctx.document.size))
            feedback = snapper?.feedback(forPoint: BoxHandles.points(next.corners)[index])
        }
        frame = next
        frameCanvas = drag.canvas
        snapFeedback = feedback
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        if let drag, e.location != drag.start || frame != nil { mouseDragged(e, ctx) }
        drag = nil
        snapper = nil
        snapFeedback = nil
        lastEvent = nil
        ctx.invalidateOverlay()
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard drag != nil, var e = lastEvent else { return }
        e.modifiers = modifiers
        mouseDragged(e, ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        dropStaleFrame(ctx)
        let current = displayedFrame(ctx)
        let corners = current.corners
        return [.path(cropShield(corners, canvas: ctx.document.bounds), .shield), .path(closedPath(corners), .dashed),
                .handles(BoxHandles.points(corners)),
                .label(geometryLabel(current.size, angle: current.angle), at: corners[2])]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        switch key {
        case .return: commitPending(ctx)
        case .escape: cancelPending(ctx)
        default: return false
        }
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        let frame = displayedFrame(ctx)
        let doc = ctx.document
        let rotation = CanvasRotation.arbitrary(degrees: -frame.angle * 180 / .pi)
        guard let geometry = ImageOps.rotationGeometry(doc.size, rotation) else { return }
        if frame.angle != 0, let reason = InkOperation.rotate.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            ctx.showMessage(reason)
            return
        }
        let center = frame.center.applying(geometry.transform)
        let width = max(1, Int(frame.size.width.rounded())), height = max(1, Int(frame.size.height.rounded()))
        let rect = IntRect(x: Int((center.x - Double(width) / 2).rounded()),
                           y: Int((center.y - Double(height) / 2).rounded()), width: width, height: height)
        let unchanged = rect == doc.bounds && frame.angle == 0
        self.frame = nil
        drag = nil
        ratio = nil
        snapper = nil
        snapFeedback = nil
        if !unchanged {
            let aligned = frame.angle == 0 ? doc : ImageOps.rotateCanvas(doc, rotation, interpolation: ctx.options.selection.interpolation)
            guard aligned.size == geometry.size else {
                ctx.showMessage("The crop rotation exceeds the supported raster or mask dimensions.")
                ctx.invalidateOverlay()
                return
            }
            ctx.document = ImageOps.crop(aligned, to: rect, deletePixels: ctx.options.selection.deleteCroppedPixels)
            ctx.viewport.center = ctx.viewport.center.applying(geometry.transform) - rect.origin.cgPoint
            ctx.commit(id.displayName)
            ctx.invalidate(nil)
        }
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        frame = nil
        ratio = nil
        drag = nil
        snapper = nil
        snapFeedback = nil
        ctx.invalidateOverlay()
    }

    /// The crop frame holds geometry only, never a document snapshot, so it can't overwrite a command's
    /// change: it stays across commands and applies to the document as it is when committed.
    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {}

    /// Forgets a frame (and any drag) drawn on a canvas of another size.
    private func dropStaleFrame(_ ctx: any ToolContext) {
        let size = ctx.document.size
        guard (frame != nil && frameCanvas != size) || (drag.map { $0.canvas != size } ?? false) else { return }
        frame = nil
        frameCanvas = nil
        drag = nil
        ratio = nil
        snapper = nil
        snapFeedback = nil
    }

    private func displayedFrame(_ ctx: any ToolContext) -> Frame {
        dropStaleFrame(ctx)
        let selected = ctx.options.selection.cropRatio
        var current = frame ?? Frame(center: ctx.document.bounds.cgRect.midpoint, size: ctx.document.size.cgSize)
        if ratio != selected, let aspect = aspectRatio(selected, size: ctx.document.size) {
            current.size.width = min(current.size.width, current.size.height * aspect)
            current.size.height = current.size.width / aspect
        }
        return current
    }

    private func aspectRatio(_ ratio: CropRatio, size: IntSize) -> Double? {
        switch ratio {
        case .free: return nil
        case .original: return size.height > 0 ? Double(size.width) / Double(size.height) : nil
        case .square: return 1
        case .ratio(let width, let height):
            let aspect = width / height
            return width > 0 && height > 0 && aspect.isFinite && aspect > 0 ? clamp(aspect, 0.001, 1000) : nil
        }
    }

    private func resize(_ frame: Frame, index: Int, delta: CGPoint, ratio: Double?) -> Frame {
        let handles = BoxHandles.points(frame.localRect.corners)
        let start = handles[index], anchor = handles[(index + 4) % 8]
        let target = start + rotate(delta, by: -frame.angle)
        let edgeX = index != 1 && index != 5, edgeY = index != 3 && index != 7
        let signX: Double = start.x < anchor.x ? -1 : 1, signY: Double = start.y < anchor.y ? -1 : 1
        var w = edgeX ? clamp((target.x - anchor.x) * signX, 1, 100_000) : frame.size.width
        var h = edgeY ? clamp((target.y - anchor.y) * signY, 1, 100_000) : frame.size.height
        if let ratio {
            if edgeX && (!edgeY || abs(w / frame.size.width - 1) >= abs(h / frame.size.height - 1)) {
                w = clamp(w, max(1, ratio), min(100_000, 100_000 * ratio))
                h = w / ratio
            } else {
                h = clamp(h, max(1, 1 / ratio), min(100_000, 100_000 / ratio))
                w = h * ratio
            }
        }
        let offset = CGPoint(x: edgeX ? anchor.x + signX * w / 2 : 0,
                             y: edgeY ? anchor.y + signY * h / 2 : 0)
        return Frame(center: frame.center + rotate(offset, by: frame.angle),
                     size: CGSize(width: w, height: h), angle: frame.angle)
    }

}

func polygonVertices(_ path: CGPath) -> [CGPoint] {
    var points: [CGPoint] = []
    path.applyWithBlock { element in
        let item = element.pointee
        if item.type == .moveToPoint || item.type == .addLineToPoint { points.append(item.points[0]) }
    }
    return points
}

/// The opening winds against the canvas so it remains a hole under either fill rule.
func cropShield(_ corners: [CGPoint], canvas: IntRect) -> CGPath {
    let shield = CGMutablePath()
    shield.addPath(closedPath(canvas.cgRect.corners))
    let opening = closedPath(corners).intersection(CGPath(rect: canvas.cgRect, transform: nil))
    let clipped = polygonVertices(opening)
    if clipped.count >= 3 {
        let area = clipped.indices.reduce(0.0) { total, i in
            let a = clipped[i], b = clipped[(i + 1) % clipped.count]
            return total + a.x * b.y - a.y * b.x
        }
        shield.addPath(closedPath(area > 0 ? clipped.reversed() : clipped))
    }
    return shield
}

private func rotate(_ p: CGPoint, by angle: Double) -> CGPoint {
    p.applying(CGAffineTransform(rotationAngle: angle))
}
