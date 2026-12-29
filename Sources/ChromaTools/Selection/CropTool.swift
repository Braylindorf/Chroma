import ChromaCore
import CoreGraphics
import Foundation
import Observation

@MainActor
package final class CropTool: Tool, SnapFeedbackProviding {
    package let id = ToolID.crop

    private struct Frame: Equatable {
        var center: CGPoint
        var size: CGSize
        var angle: Double = 0
        var fitted = false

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

    private typealias Job = CropJob<Document, CGAffineTransform>
    private var job: Job?
    private var frame: Frame?
    /// Canvas size the pending frame was drawn on. A canvas size change, rotation, crop or undo to another
    /// size makes the frame meaningless; it is dropped instead of cropping the new canvas with old coordinates.
    private var frameCanvas: IntSize?
    private var aspect: Double?
    private var drag: Drag?
    private var snapper: Snapper?
    package private(set) var snapFeedback: SnapFeedback?
    private var lastEvent: ToolEvent?
    private var straightenDrag: (start: CGPoint, canvas: IntSize)?

    @Observable @MainActor
    package final class Controls {
        package fileprivate(set) var angle: Double = 0
        package fileprivate(set) var straightening = false
    }
    package let controls = Controls()

    package var hasPendingState: Bool { job != nil || frame != nil || drag != nil || controls.straightening }
    package func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    package func activate(_ ctx: any ToolContext) {
        reset()
    }

    package func deactivate(_ ctx: any ToolContext) {
        endStraightening(ctx)
        if hasPendingState { commitPending(ctx) }
        // A refused crop has said why. Its frame doesn't outlive the tool.
        if hasPendingState { cancelPending(ctx) }
    }

    package func endStraightening(_ ctx: any ToolContext) {
        guard controls.straightening else { return }
        straightenDrag = nil
        lastEvent = nil
        controls.straightening = false
        ctx.invalidateOverlay()
    }

    package func toggleStraightening(_ ctx: any ToolContext) {
        guard job == nil, canRotate(ctx) else { return }
        if controls.straightening { endStraightening(ctx); return }
        controls.straightening = true
        ctx.invalidateOverlay()
    }

    package func setAngle(_ degrees: Double, _ ctx: any ToolContext) {
        guard job == nil, degrees.isFinite, degrees != controls.angle, canRotate(ctx) else { return }
        endStraightening(ctx)
        dropStaleFrame(ctx)
        var current = displayedFrame(ctx)
        let angle = degrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        if current.fitted {
            current = fittedFrame(canvas: ctx.document.size, aspect: current.size.width / current.size.height, angle: angle)
        } else {
            current.angle = angle
        }
        frame = current
        frameCanvas = ctx.document.size
        aspect = aspectRatio(ctx)
        updateAngle()
        ctx.invalidateOverlay()
    }

    private func canRotate(_ ctx: any ToolContext) -> Bool {
        if let reason = InkOperation.rotate.reason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
            ctx.showMessage(reason)
            return false
        }
        return true
    }

    package func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard job == nil else { return }
        dropStaleFrame(ctx)
        if controls.straightening {
            guard canRotate(ctx) else { endStraightening(ctx); return }
            straightenDrag = (e.location, ctx.document.size)
            lastEvent = nil
            ctx.invalidateOverlay()
            return
        }
        let current = displayedFrame(ctx)
        let mode: Manipulation
        if let handle = BoxHandles.hit(e.location, among: BoxHandles.points(current.corners), zoom: ctx.viewport.zoom) {
            mode = .handle(handle)
        } else {
            mode = closedPath(current.corners).contains(e.location) ? .move : .rotate
        }
        if case .rotate = mode, !canRotate(ctx) { return }
        drag = Drag(start: e.location, frame: current, mode: mode, canvas: ctx.document.size)
        snapper = ctx.makeSnapper()
        snapFeedback = nil
    }

    package func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        if straightenDrag != nil {
            lastEvent = e
            ctx.invalidateOverlay()
            return
        }
        guard let drag else { return }
        lastEvent = e
        var delta = e.location - drag.start
        var next = drag.frame
        next.fitted = false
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
                          ratio: aspectRatio(ctx))
            feedback = snapper?.feedback(forPoint: BoxHandles.points(next.corners)[index])
        }
        frame = next
        aspect = aspectRatio(ctx)
        frameCanvas = drag.canvas
        snapFeedback = feedback
        ctx.invalidateOverlay()
    }

    package func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        if let line = straightenDrag {
            if let angle = straightenAngle(e.location - line.start, viewport: ctx.viewport) {
                let current = displayedFrame(ctx)
                frame = fittedFrame(canvas: line.canvas, aspect: current.size.width / current.size.height, angle: angle)
                frameCanvas = line.canvas
                aspect = aspectRatio(ctx)
                updateAngle()
            }
            endStraightening(ctx)
            return
        }
        if let drag, e.location != drag.start || frame != nil { mouseDragged(e, ctx) }
        drag = nil
        snapper = nil
        snapFeedback = nil
        lastEvent = nil
        updateAngle()
        ctx.invalidateOverlay()
    }

    package func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard drag != nil, var e = lastEvent else { return }
        e.modifiers = modifiers
        mouseDragged(e, ctx)
    }

    package func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        dropStaleFrame(ctx)
        var current = displayedFrame(ctx)
        let lineEnd = lastEvent?.location
        let correction = straightenDrag.flatMap { line in
            lineEnd.flatMap { straightenAngle($0 - line.start, viewport: ctx.viewport) }
        }
        if let correction {
            current = fittedFrame(canvas: ctx.document.size, aspect: current.size.width / current.size.height, angle: correction)
        }
        let corners = current.corners
        var items: [OverlayItem] = [.path(cropShield(corners, canvas: ctx.document.bounds), .shield), .path(closedPath(corners), .dashed),
                .handles(BoxHandles.points(corners)),
                .label(geometryLabel(current.size, angle: current.angle), at: corners[2])]
        if (frame != nil || drag != nil || straightenDrag != nil),
           let grid = compositionPath(ctx.options.selection.cropOverlay, frame: current) {
            items.append(.path(grid, .accent))
        }
        if let line = straightenDrag, let end = lineEnd {
            items.append(.line(from: line.start, to: end, .accent))
            if let correction {
                let label = (correction * 180 / .pi).formatted(.number.precision(.fractionLength(1)))
                items.append(.label(label + "°", at: end))
            }
        }
        return items
    }

    package func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        switch key {
        case .return: startCrop(ctx, allowingDeferredCommit: true)
        case .escape:
            if controls.straightening { endStraightening(ctx) } else { cancelPending(ctx) }
        default: return false
        }
        return true
    }

    package func commitPending(_ ctx: any ToolContext) {
        if job != nil { finishSubmittedCrop(ctx) }
        else { startCrop(ctx, allowingDeferredCommit: false) }
    }

    private func startCrop(_ ctx: any ToolContext, allowingDeferredCommit: Bool) {
        guard job == nil else { return }
        ctx.finishReleasedPaint()
        SelectionTools.finishMatches(in: ctx)
        dropStaleFrame(ctx)
        let frame = displayedFrame(ctx)
        let doc = ctx.document
        let options = ctx.options.selection
        if frame.angle != 0, !canRotate(ctx) { return }
        if options.cropOutput != CropOutput(),
           let reason = InkOperation.imageSize.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            ctx.showMessage(reason)
            return
        }
        let rotation = CanvasRotation.arbitrary(degrees: -frame.angle * 180 / .pi)
        guard let geometry = ImageOps.rotationGeometry(doc.size, rotation) else { return }
        let center = frame.center.applying(geometry.transform)
        let aligned = CGRect(origin: center - CGPoint(x: frame.size.width / 2, y: frame.size.height / 2), size: frame.size)
        var rect: IntRect
        var samplingRect: CGRect?
        if frame.fitted && frame.angle != 0 {
            // Inset to pixel boundaries so the output footprint stays inside the source image.
            let x = Int(aligned.minX.rounded(.up)), y = Int(aligned.minY.rounded(.up))
            rect = IntRect(x: x, y: y, width: Int(aligned.maxX.rounded(.down)) - x,
                           height: Int(aligned.maxY.rounded(.down)) - y)
            if rect.isEmpty {
                // A very narrow frame, or a tiny source, may have no whole aligned pixel.
                // Sample that exact plane into at least one output pixel per side.
                samplingRect = aligned
                rect = IntRect(x: x, y: y, width: max(1, rect.width), height: max(1, rect.height))
            }
        } else {
            let width = max(1, Int(frame.size.width.rounded())), height = max(1, Int(frame.size.height.rounded()))
            rect = IntRect(x: Int((center.x - Double(width) / 2).rounded()),
                           y: Int((center.y - Double(height) / 2).rounded()), width: width, height: height)
        }
        do {
            guard let plan = try ImageOps.prepareCrop(doc, rotation: geometry, rect: rect, samplingRect: samplingRect,
                                                      aspect: frame.size.width / frame.size.height, output: options.cropOutput,
                                                      deletePixels: options.deleteCroppedPixels, interpolation: options.interpolation)
            else {
                reset()
                ctx.invalidateOverlay()
                return
            }
            if allowingDeferredCommit && (doc.size.area > 512 * 512 || plan.size.area > 512 * 512
                                          || doc.layerTree.prefix(12).count(where: { _ in true }) == 12) {
                reset()
                job = Job(in: ctx, mapping: plan.transform, operation: plan.apply) { [weak self, weak ctx] job in
                    guard let self, let ctx else { return }
                    self.publish(job, ctx)
                }
                ctx.invalidateOverlay()
            } else {
                complete(try plan.apply { true }, transform: plan.transform, ctx)
            }
        } catch {
            ctx.showMessage(error.localizedDescription)
            ctx.invalidateOverlay()
        }
    }

    func finishSubmittedCrop(_ ctx: any ToolContext) {
        if let job { job.wait(); publish(job, ctx) }
    }

    private func publish(_ job: Job, _ ctx: any ToolContext) {
        guard self.job === job else { return }
        self.job = nil
        guard let result = job.result(in: ctx) else { ctx.invalidateOverlay(); return }
        switch result {
        case .success(let document): complete(document, transform: job.mapping, ctx)
        case .failure(let error):
            ctx.showMessage(error.localizedDescription)
            ctx.invalidateOverlay()
        }
    }

    private func complete(_ document: Document, transform: CGAffineTransform, _ ctx: any ToolContext) {
        reset()
        ctx.document = document
        ctx.viewport.center = ctx.viewport.center.applying(transform)
        ctx.commit(id.displayName)
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
    }

    package func cancelPending(_ ctx: any ToolContext) {
        job?.cancel()
        job = nil
        reset()
        ctx.invalidateOverlay()
    }

    /// A command drains a submitted crop but keeps an unsubmitted frame for the updated document.
    package func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        finishSubmittedCrop(ctx)
        endStraightening(ctx)
    }

    private func reset() {
        frame = nil
        frameCanvas = nil
        drag = nil
        aspect = nil
        snapper = nil
        snapFeedback = nil
        lastEvent = nil
        straightenDrag = nil
        if controls.straightening { controls.straightening = false }
        updateAngle()
    }

    private func updateAngle() {
        let degrees = (frame?.angle ?? 0) * 180 / .pi
        if controls.angle != degrees { controls.angle = degrees }
    }

    /// Forgets a frame or gesture drawn on a canvas of another size.
    private func dropStaleFrame(_ ctx: any ToolContext) {
        let size = ctx.document.size
        if (frame != nil && frameCanvas != size) || (drag.map { $0.canvas != size } ?? false)
            || (straightenDrag.map { $0.canvas != size } ?? false) {
            reset()
        }
    }

    private func displayedFrame(_ ctx: any ToolContext) -> Frame {
        let selected = aspectRatio(ctx)
        var current = frame ?? Frame(center: ctx.document.bounds.cgRect.midpoint, size: ctx.document.size.cgSize)
        if aspect != selected, let selected {
            if current.fitted { return fittedFrame(canvas: ctx.document.size, aspect: selected, angle: current.angle) }
            current.size.width = min(current.size.width, current.size.height * selected)
            current.size.height = current.size.width / selected
        }
        return current
    }

    private func aspectRatio(_ ctx: any ToolContext) -> Double? {
        let options = ctx.options.selection
        let size = ctx.document.size
        if InkOperation.imageSize.reason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) == nil,
           let aspect = options.cropOutput.aspect { return aspect }
        switch options.cropRatio {
        case .free: return nil
        case .original: return size.height > 0 ? Double(size.width) / Double(size.height) : nil
        case .square: return 1
        case .ratio(let width, let height):
            let aspect = width / height
            return width > 0 && height > 0 && aspect.isFinite && aspect > 0 ? clamp(aspect, 0.001, 1000) : nil
        }
    }

    private func straightenAngle(_ direction: CGPoint, viewport: Viewport) -> Double? {
        guard hypot(direction.x * viewport.pixelAspect, direction.y) * viewport.zoom >= 3 else { return nil }
        let angle = atan2(direction.y, direction.x)
        let turn = Double.pi / 2
        let correction = angle - (angle / turn).rounded() * turn
        return abs(correction) < 1e-10 ? 0 : correction
    }

    private func fittedFrame(canvas: IntSize, aspect: Double, angle: Double) -> Frame {
        let c = abs(cos(angle)), s = abs(sin(angle))
        let w = Double(canvas.width), h = Double(canvas.height)
        // The projected width and height of a centered rectangle bound its scale.
        let height = min(w / (aspect * c + s), h / (aspect * s + c))
        return Frame(center: CGPoint(x: w / 2, y: h / 2), size: CGSize(width: height * aspect, height: height),
                     angle: angle, fitted: true)
    }

    private func compositionPath(_ overlay: CropOverlay, frame: Frame) -> CGPath? {
        guard overlay != .none else { return nil }
        let path = CGMutablePath()
        func point(_ x: Double, _ y: Double) -> CGPoint {
            frame.center + rotate(CGPoint(x: (x - 0.5) * frame.size.width, y: (y - 0.5) * frame.size.height),
                                  by: frame.angle)
        }
        func line(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) {
            path.move(to: point(x0, y0))
            path.addLine(to: point(x1, y1))
        }
        if overlay == .diagonal {
            let side = min(frame.size.width, frame.size.height)
            let x = side / frame.size.width, y = side / frame.size.height
            line(0, 0, x, y)
            line(1, 0, 1 - x, y)
            line(0, 1, x, 1 - y)
            line(1, 1, 1 - x, 1 - y)
            return path
        }
        let golden = (3 - sqrt(5.0)) / 2
        let fractions: [Double] = switch overlay {
        case .ruleOfThirds: [1.0 / 3, 2.0 / 3]
        case .grid: (1..<8).map { Double($0) / 8 }
        case .goldenRatio: [golden, 1 - golden]
        default: []
        }
        for f in fractions {
            line(f, 0, f, 1)
            line(0, f, 1, f)
        }
        return path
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
                let maxWidth = min(100_000, 100_000 * ratio)
                w = clamp(w, min(maxWidth, max(1, ratio)), maxWidth)
                h = w / ratio
            } else {
                let maxHeight = min(100_000, 100_000 / ratio)
                h = clamp(h, min(maxHeight, max(1, 1 / ratio)), maxHeight)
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
