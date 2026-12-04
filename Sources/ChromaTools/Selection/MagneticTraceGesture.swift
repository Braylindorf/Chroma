import ChromaCore
import CoreGraphics

/// Tracks fastening points and the live edge preview shared by the Magnetic Lasso and Freeform Pen.
@MainActor
final class MagneticTraceGesture {
    private struct Options {
        var magneticWidth: Double = 10
        var magneticContrast: Double = 0.1
        var magneticFrequency: Double = 57
    }

    private let worker = MagneticTraceWorker()
    private var generation = 0
    private var checkpoint: SelectionCheckpoint?
    private var options = Options()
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

    var isActive: Bool { !segments.isEmpty }

    func matches(_ ctx: any ToolContext) -> Bool { checkpoint == SelectionCheckpoint(ctx) }

    /// Captures a regional reader. Composite pixels are read only by the worker.
    func begin(_ event: ToolEvent, width: Double, contrast: Double, frequency: Double, _ ctx: any ToolContext) -> Bool {
        guard ctx.document.bounds.contains(event.pixel) else { return false }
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
            return false
        }
        checkpoint = SelectionCheckpoint(ctx)
        options = Options(magneticWidth: width, magneticContrast: contrast, magneticFrequency: frequency)
        canvas = snapshot.bounds
        fasten([event.location])
        markPointer(event)
        return true
    }

    /// Returns true when the click closes the contour.
    func click(_ event: ToolEvent, _ ctx: any ToolContext) -> Bool {
        let point = event.location
        if let first = segments.first?.first, segments.count >= 2, first.distance(to: point) * ctx.viewport.zoom <= 7 {
            if !trace.isEmpty { fasten(segment(to: point)) }
            return true
        }
        fasten(event.modifiers.contains(.option) ? [point] : segment(to: point))
        if event.clickCount > 1 { return true }
        markPointer(event)
        ctx.invalidateOverlay()
        return false
    }

    private func markPointer(_ event: ToolEvent) {
        optionHeld = event.modifiers.contains(.option)
        pointer = event.location
    }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let anchor = segments.last?.last else { return }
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

    func overlay() -> [OverlayItem] {
        guard let anchor = segments.last?.last else { return [] }
        let line = CGMutablePath()
        let tail = !freehand.isEmpty ? [anchor] + freehand : (trace.isEmpty ? [anchor, pointer ?? anchor] : trace)
        line.addLines(between: tail)
        let handles = segments.suffix(24).compactMap(\.last)
        return [.path(fixed, .dashed), .path(line, .accent), .handles(handles)]
    }

    func deleteAnchor(_ ctx: any ToolContext) {
        segments.removeLast()
        resetTrace()
        freehand.removeAll()
        fixed = CGMutablePath()
        for segment in segments { addToFixedPath(segment) }
        if segments.isEmpty { reset() }
        ctx.invalidateOverlay()
    }

    func takePoints(_ ctx: any ToolContext) -> [CGPoint] {
        defer { reset() }
        guard matches(ctx) else { return [] }
        if !freehand.isEmpty { fastenFreehand() }
        if let tracedPointer, let pointer, tracedPointer.distance(to: pointer) <= 3, !trace.isEmpty {
            fasten(trace)
        }
        return segments.flatMap { $0 }
    }

    private func receive(_ path: [CGPoint], generation: Int, point: CGPoint, width: Double, _ ctx: any ToolContext) {
        guard self.generation == generation, let anchor = segments.last?.last, let pointer,
              matches(ctx), !optionHeld, freehand.isEmpty,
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

    func reset() {
        resetTrace()
        segments = []
        fixed = CGMutablePath()
        source = nil
        checkpoint = nil
        pointer = nil
        freehand = []
        optionHeld = false
    }

    private func bounded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: clamp(point.x, Double(canvas.minX), Double(canvas.maxX)),
                y: clamp(point.y, Double(canvas.minY), Double(canvas.maxY)))
    }
}
