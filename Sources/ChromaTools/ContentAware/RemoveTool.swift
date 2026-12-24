import ChromaCore
import CoreGraphics
import Dispatch

@MainActor
final class RemoveTool: ContentAwareTool {
    private struct Stroke: Sendable {
        let diameter: Double
        let limit: IntRect
        let straight: Bool
        var points: [CGPoint] = []
        var bounds = IntRect.zero

        mutating func append(_ point: CGPoint) {
            guard let last = points.last else {
                points.append(point)
                setBounds(from: point, to: point)
                return
            }
            if straight, let start = points.first {
                let delta = point - start
                let angle = (atan2(delta.y, delta.x) / (.pi / 4)).rounded() * (.pi / 4)
                let end = start + CGPoint(x: cos(angle), y: sin(angle)) * delta.length
                points = start == end ? [start] : [start, end]
                bounds = .zero
                setBounds(from: start, to: end)
                return
            }
            guard last != point else { return }
            points.append(point)
            setBounds(from: last, to: point)
        }

        private mutating func setBounds(from a: CGPoint, to b: CGPoint) {
            let r = diameter / 2 + 1
            let rect = CGRect(x: min(a.x, b.x) - r, y: min(a.y, b.y) - r,
                              width: abs(a.x - b.x) + 2 * r, height: abs(a.y - b.y) + 2 * r)
            let hit = rect.intersection(limit.cgRect)
            if !hit.isNull, !hit.isEmpty { bounds = bounds.union(IntRect(enclosing: hit)) }
        }

        func rasterize(in context: CGContext) {
            guard let first = points.first else { return }
            if points.count == 1 {
                let radius = diameter / 2
                context.fillEllipse(in: CGRect(x: first.x - radius, y: first.y - radius,
                                               width: diameter, height: diameter))
            } else {
                context.setLineWidth(diameter)
                context.addLines(between: points)
                context.strokePath()
            }
        }

        var preview: OverlayItem {
            let step = max(1, (points.count + 126) / 127)
            var samples = stride(from: 0, to: points.count, by: step).map { points[$0] }
            if let last = points.last, samples.last != last { samples.append(last) }
            return .selectionStroke(points: samples, diameter: diameter, subtracting: true)
        }
    }

    private struct Batch {
        let strokes: [Stroke]
        let sampleAllLayers: Bool
    }

    private var stroke: Stroke?
    private var strokeOptions = ContentAwareOptions()
    private var staged: [Stroke] = []
    private var queued: [Batch] = []
    private var revision: UInt64 = 0

    init() { super.init(.remove) }
    override var hasPendingState: Bool { super.hasPendingState || stroke != nil || !staged.isEmpty || !queued.isEmpty }

    override func cursor(_ ctx: any ToolContext) -> ToolCursor {
        .brush(diameter: stroke?.diameter ?? Self.diameter(ctx.options.contentAware.removeDiameter))
    }

    override func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard e.location.x.isFinite, e.location.y.isFinite else { return }
        ctx.finishReleasedPaint()
        guard edit(ctx, sampleAllLayers: false) != nil else { return }
        if revision != ctx.documentRevision { staged.removeAll(); queued.removeAll() }
        revision = ctx.documentRevision
        strokeOptions = ctx.options.contentAware
        let document = ctx.document
        let limit = document.selection.map { $0.bounds ?? .zero } ?? document.bounds
        stroke = Stroke(diameter: Self.diameter(strokeOptions.removeDiameter), limit: limit,
                        straight: e.modifiers.contains(.shift))
        stroke?.append(e.location)
        ctx.invalidateOverlay()
    }

    override func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard stroke != nil, e.location.x.isFinite, e.location.y.isFinite else { return }
        stroke?.append(e.location)
        ctx.invalidateOverlay()
    }

    override func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard stroke != nil else { return }
        guard revision == ctx.documentRevision else { cancelPending(ctx); return }
        mouseDragged(e, ctx)
        if let stroke, !stroke.bounds.isEmpty { staged.append(stroke) }
        stroke = nil
        if strokeOptions.removeAfterEachStroke { submit(ctx) }
        ctx.invalidateOverlay()
    }

    override func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        var items = staged.suffix(32).map(\.preview)
        if let stroke { items.append(stroke.preview) }
        return items
    }

    override func commitPending(_ ctx: any ToolContext) {
        if stroke != nil {
            stroke = nil
            ctx.invalidateOverlay()
        }
        if !staged.isEmpty {
            submit(ctx)
        } else {
            super.commitPending(ctx)
        }
    }

    override func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        if key == .return, !staged.isEmpty, stroke == nil {
            submit(ctx)
            return true
        }
        return super.keyDown(key, modifiers: modifiers, ctx)
    }

    // Disclosure must finish submitted batches without submitting or discarding the next one.
    func finishSubmittedStrokes(_ ctx: any ToolContext) { super.commitPending(ctx) }

    func groupDisclosureDidChange(from previous: UInt64, in ctx: any ToolContext) {
        if revision == previous { revision = ctx.documentRevision }
    }

    override func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        stroke = nil
        staged.removeAll()
        super.resolvePendingBeforeCommand(removing: layers, ctx)
        ctx.invalidateOverlay()
    }

    override func cancelPending(_ ctx: any ToolContext) {
        let touched = stroke != nil || !staged.isEmpty
        staged.removeAll()
        queued.removeAll()
        stroke = nil
        super.cancelPending(ctx)
        if touched { ctx.invalidateOverlay() }
    }

    override func didFinish(_ ctx: any ToolContext) {
        revision = ctx.documentRevision
        if !queued.isEmpty { startStrokes(queued.removeFirst(), ctx) }
    }

    func fillSelection(_ ctx: any ToolContext, sampleAllLayers: Bool, opacity: Float, blendMode: BlendMode) {
        guard let selection = ctx.document.selection, let edit = edit(ctx, sampleAllLayers: sampleAllLayers) else { return }
        start(edit, named: "Content-Aware Fill", ctx) { _ in
            guard let area = try ContentAwareMask(selection, canvas: edit.destination.bounds) else {
                throw ContentAwareError.empty
            }
            return (.fill(donorSelection: nil, opacity: opacity, blendMode: blendMode), area)
        }
    }

    private func submit(_ ctx: any ToolContext) {
        guard !staged.isEmpty else { return }
        guard revision == ctx.documentRevision else { cancelPending(ctx); return }
        let batch = Batch(strokes: staged, sampleAllLayers: strokeOptions.removeSampleAllLayers)
        staged.removeAll()
        if isFilling { queued.append(batch) }
        else { startStrokes(batch, ctx) }
        ctx.invalidateOverlay()
    }

    private func startStrokes(_ batch: Batch, _ ctx: any ToolContext) {
        guard let edit = edit(ctx, sampleAllLayers: batch.sampleAllLayers) else { return }
        let strokes = batch.strokes
        start(edit, named: "Remove", ctx) { cancellation in
            let rect = strokes.reduce(IntRect.zero) { $0.union($1.bounds) }
            try ContentAwareMask.checkSize(rect)
            guard !rect.isEmpty else { throw ContentAwareError.empty }
            var coverage = GrayBuffer(size: rect.size)
            try coverage.data.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: rect.width, height: rect.height,
                                              bitsPerComponent: 8, bytesPerRow: rect.width,
                                              space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                    throw ContentAwareError.areaTooLarge
                }
                context.translateBy(x: -CGFloat(rect.x), y: CGFloat(rect.maxY))
                context.scaleBy(x: 1, y: -1)
                context.setFillColor(gray: 1, alpha: 1)
                context.setStrokeColor(gray: 1, alpha: 1)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                for stroke in strokes {
                    try cancellation.check()
                    stroke.rasterize(in: context)
                }
            }
            if let selection = edit.destination.selection {
                for y in 0..<rect.height {
                    try cancellation.check()
                    for x in 0..<rect.width {
                        coverage[x, y] = UInt8(Int(coverage[x, y]) * Int(selection[x + rect.x, y + rect.y]) / 255)
                    }
                }
            }
            guard coverage.nonZeroBounds() != nil else { throw ContentAwareError.empty }
            return (.fill(donorSelection: edit.destination.selection), ContentAwareMask(rect: rect, coverage: coverage))
        }
    }

    private static func diameter(_ value: Double) -> Double { value.isFinite ? clamp(value, 1, 5000) : 30 }
}
