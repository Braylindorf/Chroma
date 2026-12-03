import ChromaCore
import Dispatch
import Synchronization

/// A brush can use the pending sample on its raster worker. Both consumers share one average.
final class CMYKSampleJob: Sendable {
    private let sample: @Sendable () -> CMYKSample
    private let cached = Mutex<CMYKSample?>(nil)
    @MainActor var heldForFirstDab = false

    init(_ sample: @escaping @Sendable () -> CMYKSample) { self.sample = sample }

    func value() -> CMYKSample {
        cached.withLock { value in
            if let value { return value }
            let result = sample()
            value = result
            return result
        }
    }
}

/// A paint action captures its swatch at input time, including an unpublished area sample.
public struct PaintInk: Sendable {
    let stored: CMYKSample
    let pending: CMYKSampleJob?

    public var immediate: CMYKSample? { pending == nil ? stored : nil }

    /// Call on a worker, or after the editor's command boundary.
    public func resolved() -> CMYKSample { pending?.value() ?? stored }
}

public extension ToolContext {
    func paintInk(format: CMYKFormat, background: Bool = false, forFirstDab: Bool = false) -> PaintInk {
        let stored = background ? document.backgroundInk ?? .paper(format) : document.foregroundInk ?? .black(format)
        let sampler = pendingTool(for: .eyedropper) as? CMYKEyedropper
        return PaintInk(stored: stored, pending: sampler?.latestSample(background: background, forFirstDab: forFirstDab))
    }

    func replacePaintInk(_ value: CMYKSample, background: Bool) {
        replacePaintInk(PaintInk(stored: value, pending: nil), background: background)
    }

    func replacePaintInk(_ value: PaintInk, background: Bool) {
        (tool(for: .eyedropper) as? CMYKEyedropper)?.replace(value, background: background, self)
    }
}

@MainActor final class CMYKEyedropper: Tool {
    let id: ToolID = .eyedropper
    private let queue = DispatchQueue(label: "Chroma native area samples", qos: .userInitiated)
    private final class Gesture {
        var key: Key?
        var profile: CMYKProfile?
        var format: CMYKFormat?
        var latest: CMYKSampleJob?
        var ready: CMYKSample?
        var worker: AreaPaintWorker<CMYKSampleJob, (CMYKSampleJob, CMYKSample)>?
    }

    private var pending: [Gesture] = []
    private var current: Gesture?
    var hasPendingState: Bool { !pending.isEmpty }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        current = Gesture()
        sample(e, ctx)
    }
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) { sample(e, ctx) }
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        sample(e, ctx)
        current = nil
    }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .eyedropper }

    private struct Key: Equatable, Sendable {
        let revision: Int
        let layer: LayerID?
        let rect: IntRect
        let merged, background, pointSample: Bool
    }
    private struct Request: Sendable {
        let key: Key
        let document: Document
        let raster: CMYKRaster?
        let format: CMYKFormat

        func average() -> CMYKSample {
            let rect = key.rect
            if key.pointSample, !key.merged { return raster?.sample(at: rect.origin) ?? .clear }
            var ink = SIMD4<Double>.zero
            var alpha = 0.0
            for y in rect.minY..<rect.maxY {
                if key.merged {
                    for pixel in document.mergedInkRow(at: IntPoint(x: rect.x, y: y), width: rect.width) {
                        ink += SIMD4<Double>(pixel.ink)
                        alpha += Double(pixel.alpha)
                    }
                } else if let raster {
                    for x in rect.minX..<rect.maxX {
                        let pixel = AssociatedInks(raster.sample(at: IntPoint(x: x, y: y)), format: format)
                        ink += SIMD4<Double>(pixel.ink)
                        alpha += Double(pixel.alpha)
                    }
                }
            }
            var average = AssociatedInks()
            average.ink = SIMD4<Float>(ink / Double(rect.area))
            average.alpha = Float(alpha / Double(rect.area))
            return average.quantized(to: format)
        }
    }

    /// Capture the latest request for this target, including one still averaging its pixels.
    func latestSample(background: Bool, forFirstDab: Bool) -> CMYKSampleJob? {
        let job = pending.last { $0.key?.background == background }?.latest
        if forFirstDab { job?.heldForFirstDab = true }
        return job
    }

    /// A manual edit supersedes earlier requests for this swatch. Strokes retain their own
    /// reference to the sampled recipe, so replacing the swatch cannot recolor queued paint.
    func replace(_ recipe: PaintInk, background: Bool, _ ctx: any ToolContext) {
        pending.removeAll { gesture in
            guard gesture.key?.background == background else { return false }
            gesture.worker?.cancel()
            if gesture === current { current = nil }
            return true
        }
        guard let job = recipe.pending else { ctx.setSampledInk(recipe.stored, background: background); return }
        let gesture = Gesture()
        gesture.key = Key(revision: ctx.structureRevision, layer: nil, rect: .zero, merged: false,
                          background: background, pointSample: true)
        gesture.format = ctx.document.inkFormat
        gesture.profile = ctx.document.cmykProfile
        gesture.latest = job
        pending.append(gesture)
        submit(job, gesture: gesture, ctx)
    }

    private func submit(_ job: CMYKSampleJob, gesture: Gesture, _ ctx: any ToolContext) {
        if gesture.worker == nil {
            gesture.worker = AreaPaintWorker(queue: queue, render: { ($0, $0.value()) }, notify: { [weak self, weak ctx] in
                guard let self, let ctx else { return }
                publish(ctx)
            })
        }
        gesture.worker?.submit(job)
    }

    func release(_ job: CMYKSampleJob, _ ctx: any ToolContext) {
        job.heldForFirstDab = false
        publish(ctx)
    }

    private func sample(_ e: ToolEvent, _ ctx: any ToolContext) {
        let doc = e.inputDocument(ctx.document)
        guard let gesture = current, doc.bounds.contains(e.pixel), let format = doc.inkFormat else { return }
        let options = (e.input?.options ?? ctx.options).paint
        let merged = options.eyedropperSampleAllLayers
        let raster = doc.activeLayer?.inkRaster
        guard merged || raster != nil else { ctx.showMessage("Choose a CMYK pixel layer."); return }
        let size = clamp(options.eyedropperSampleSize, 1, 101) | 1
        let rect = IntRect(x: e.pixel.x-size/2, y: e.pixel.y-size/2, width: size, height: size).intersection(doc.bounds)
        let key = Key(revision: ctx.structureRevision, layer: doc.activeLayerID, rect: rect,
                      merged: merged, background: e.modifiers.contains(.option), pointSample: size == 1)
        guard key != gesture.key else { return }
        let request = Request(key: key, document: doc, raster: raster, format: format)
        gesture.profile = doc.cmykProfile
        gesture.format = format
        let job = CMYKSampleJob { request.average() }
        gesture.key = key
        gesture.latest = job
        gesture.ready = nil
        if pending.last !== gesture { pending.append(gesture) }
        if rect.area > 1 && ctx.supportsDeferredBrushCommit {
            submit(job, gesture: gesture, ctx)
        } else {
            gesture.worker?.cancel()
            gesture.worker = nil
            gesture.ready = job.value()
            publish(ctx)
        }
    }

    private func publish(_ ctx: any ToolContext, atCommandBoundary: Bool = false) {
        while let gesture = pending.first, let job = gesture.latest, let key = gesture.key {
            if let (completed, sample) = gesture.worker?.takeResult(), completed === job { gesture.ready = sample }
            guard let ink = gesture.ready, atCommandBoundary || !job.heldForFirstDab else { break }
            pending.removeFirst()
            gesture.worker = nil
            guard gesture.format == ctx.document.inkFormat, gesture.profile?.digest == ctx.document.cmykProfile?.digest else { continue }
            if (key.background ? ctx.document.backgroundInk : ctx.document.foregroundInk) != ink {
                ctx.setSampledInk(ink, background: key.background)
            }
        }
    }

    func commitPending(_ ctx: any ToolContext) {
        for gesture in pending { gesture.worker?.drain() }
        publish(ctx, atCommandBoundary: true)
        current = nil
    }
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if !includeInProgress { commitPending(ctx) }
    }
    func cancelPending(_ ctx: any ToolContext) {
        for gesture in pending { gesture.worker?.cancel() }
        pending.removeAll()
        current = nil
    }
}
