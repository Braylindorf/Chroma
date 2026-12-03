import ChromaCore
import CoreGraphics

@MainActor
final class MagneticLassoTool: Tool {
    let id: ToolID = .magneticLasso
    private let worker = MagneticTraceWorker()
    private let edits = SelectionEditQueue<CGPath>(name: ToolID.magneticLasso.displayName)
    private var generation = 0
    private var options = SelectionOptions()
    private var mode = SelectionMode.replace
    private var source: MagneticTraceWorker.Source?
    private var canvas = IntRect.zero
    private var segments: [[CGPoint]] = []
    private var fixed = CGMutablePath()
    private var pointer: CGPoint?
    private var trace: [CGPoint] = []
    private var tracedPointer: CGPoint?
    private var freehand: [CGPoint] = []
    private var lastRequest: CGPoint?
    private var optionHeld = false

    var hasPendingState: Bool { !segments.isEmpty || edits.isRunning }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        let point = event.location
        if !segments.isEmpty, !edits.matches(ctx) { cancelPending(ctx) }
        if segments.isEmpty {
            guard ctx.document.bounds.contains(event.pixel) else { return }
            ctx.finishReleasedPaint()
            edits.finish(in: ctx)
            let snapshot = ctx.document
            if let exact = ctx.exactCompositeSource() {
                source = { .exact(try exact($0), $0, maxDimension: $1) }
            // Tracing doesn't need exact samples, so 16-bit Lab, which has no exact composite, uses this image too.
            } else if ctx.document.exact16BitEditingUnavailableReason == nil || ctx.document.exactCompositeReason != nil,
                      let analysis = ctx.foregroundAnalysisSource() {
                source = {
                    let sample = try analysis(snapshot, $0, $1)
                    return .image(sample.image, sample.region)
                }
            } else {
                ctx.showMessage("The visible image is unavailable for edge tracing.")
                return
            }
            edits.beginGesture(in: ctx)
            options = (event.input?.options ?? ctx.options).selection
            mode = SelectionMode(starting: event.modifiers, fallback: options.mode)
            canvas = snapshot.bounds
            fasten([point])
        } else if let first = segments.first?.first,
                  segments.count >= 2, first.distance(to: point) * ctx.viewport.zoom <= 7 {
            if !trace.isEmpty { fasten(segment(to: point)) }
            commitPending(ctx)
            return
        } else {
            let alternate = event.modifiers.contains(.option)
            fasten(alternate ? [point] : segment(to: point))
            if event.clickCount > 1 { commitPending(ctx); return }
        }
        optionHeld = event.modifiers.contains(.option)
        pointer = point
        ctx.invalidateOverlay()
    }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let anchor = segments.last?.last else { return }
        guard edits.matches(ctx) else { cancelPending(ctx); return }
        let point = bounded(event.location)
        let alternate = event.modifiers.contains(.option)
        if optionHeld != alternate { resetTrace() }
        optionHeld = alternate
        pointer = point
        if !alternate, let source {
            let width = clamp(options.magneticWidth, 1, 256)
            if anchor.distance(to: point) > max(width * 1.5, 80), let lastRequest, lastRequest != anchor {
                fasten(segment(to: lastRequest))
            }
            if lastRequest.map({ $0.distance(to: point) >= 0.5 }) ?? true,
               let currentAnchor = segments.last?.last, currentAnchor != point {
                lastRequest = point
                let generation = generation
                let contrast = Float(clamp(options.magneticContrast, 0, 1))
                worker.submit(.init(generation: generation, anchor: currentAnchor, pointer: point, canvas: canvas,
                                    width: width, contrast: contrast, source: source) { [weak self, weak ctx] path in
                    guard let self, let ctx else { return }
                    self.receive(path, generation: generation, point: point, width: width, ctx)
                })
            }
        }
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard !segments.isEmpty else { return }
        if event.modifiers.contains(.option) {
            if freehand.isEmpty { resetTrace() }
            let point = bounded(event.location)
            if freehand.last.map({ $0.distance(to: point) * ctx.viewport.zoom >= 0.5 }) ?? true {
                freehand.append(point)
            }
            pointer = point
            ctx.invalidateOverlay()
        } else {
            if !freehand.isEmpty { fastenFreehand() }
            mouseMoved(event, ctx)
        }
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        if !freehand.isEmpty {
            freehand.append(bounded(event.location))
            fastenFreehand()
            ctx.invalidateOverlay()
        }
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard let pointer, !segments.isEmpty else { return }
        mouseMoved(ToolEvent(location: pointer, modifiers: modifiers), ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let anchor = segments.last?.last else { return edits.preview.map { [.path($0, .dashed)] } ?? [] }
        let line = CGMutablePath()
        let tail = !freehand.isEmpty ? [anchor] + freehand : (trace.isEmpty ? [anchor, pointer ?? anchor] : trace)
        line.addLines(between: tail)
        let handles = segments.suffix(24).compactMap(\.last)
        return [.path(fixed, .dashed), .path(line, .accent), .handles(handles)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .return: commitPending(ctx)
        case .escape: cancelPending(ctx)
        case .delete where !segments.isEmpty:
            segments.removeLast()
            resetTrace()
            freehand.removeAll()
            fixed = CGMutablePath()
            for segment in segments { addToFixedPath(segment) }
            if segments.isEmpty { resetGeometry() }
            ctx.invalidateOverlay()
        default: return false
        }
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        guard !segments.isEmpty else { edits.finish(in: ctx); return }
        if !freehand.isEmpty { fastenFreehand() }
        if let tracedPointer, let pointer, tracedPointer.distance(to: pointer) <= 3, !trace.isEmpty {
            fasten(trace)
        }
        let points = segments.flatMap { $0 }
        let size = canvas.size, options = options, mode = mode
        resetGeometry()
        defer { ctx.invalidateOverlay() }
        guard points.count >= 3, edits.matches(ctx) else { return }
        edits.submit(.init(preview: closedPath(points), canRunInline: size.area <= 65_536 && options.feather <= 16) { base in
            try Task.checkCancellation()
            let mask = SelectionOps.polygon(points, canvas: size, antiAlias: options.antiAlias, feather: options.feather)
            return .comparing(SelectionGesture.combine(mask, with: base, mode: mode), with: base)
        }, in: ctx)
    }

    func deactivate(_ ctx: any ToolContext) { finishReleased(ctx) }
    func resolvePendingBeforeCommand(removing _: Set<LayerID>, _ ctx: any ToolContext) { finishReleased(ctx) }

    func cancelPending(_ ctx: any ToolContext) {
        resetGeometry()
        edits.cancel()
        ctx.invalidateOverlay()
    }

    private func finishReleased(_ ctx: any ToolContext) {
        resetGeometry()
        edits.finish(in: ctx)
        ctx.invalidateOverlay()
    }

    private func receive(_ path: [CGPoint], generation: Int, point: CGPoint, width: Double, _ ctx: any ToolContext) {
        guard self.generation == generation, let anchor = segments.last?.last, let pointer,
              edits.matches(ctx), !optionHeld, freehand.isEmpty,
              point.distance(to: pointer) <= max(3, width * 0.5) else { return }
        trace = path
        tracedPointer = point
        let spacing = (100 - clamp(options.magneticFrequency, 0, 100) * 0.84) / max(ctx.viewport.zoom, 0.01)
        if let end = path.last, anchor.distance(to: end) >= min(spacing, max(width, 64)) { fasten(path) }
        ctx.invalidateOverlay()
    }

    private func segment(to point: CGPoint) -> [CGPoint] {
        if let tracedPointer, tracedPointer.distance(to: point) <= max(3, clamp(options.magneticWidth, 1, 256) * 0.5) {
            return trace
        }
        return [point]
    }

    private func fastenFreehand() {
        fasten(freehand)
        freehand.removeAll(keepingCapacity: true)
    }

    private func fasten(_ segment: [CGPoint]) {
        guard let point = segment.last, segments.last?.last != point else { return }
        let new = segment.first == segments.last?.last ? Array(segment.dropFirst()) : segment
        segments.append(new)
        addToFixedPath(new)
        resetTrace()
    }

    private func addToFixedPath(_ points: [CGPoint]) {
        for point in points {
            if fixed.isEmpty { fixed.move(to: point) }
            else { fixed.addLine(to: point) }
        }
    }

    private func resetTrace() {
        generation += 1
        worker.discardWaiting()
        lastRequest = nil
        tracedPointer = nil
        trace = []
    }

    private func resetGeometry() {
        resetTrace()
        segments = []
        fixed = CGMutablePath()
        source = nil
        pointer = nil
        freehand = []
        optionHeld = false
    }

    private func bounded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: clamp(point.x, Double(canvas.minX), Double(canvas.maxX)),
                y: clamp(point.y, Double(canvas.minY), Double(canvas.maxY)))
    }
}
