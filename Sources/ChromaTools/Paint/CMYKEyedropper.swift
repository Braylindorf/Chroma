import ChromaCore
import CoreGraphics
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
    /// The latest ink asked for one swatch, until it is published.
    private final class Target {
        let background: Bool
        var profile: CMYKProfile?
        var format: CMYKFormat?
        var latest: CMYKSampleJob?
        var ready: CMYKSample?
        var worker: AreaPaintWorker<CMYKSampleJob, (CMYKSampleJob, CMYKSample)>?

        init(background: Bool) { self.background = background }

        func cancel() {
            worker?.cancel()
            worker = nil
        }
    }

    /// One press. Each swatch has its own target, so ⌥ pressed during a drag leaves the last ink sampled for the other alone.
    private final class Gesture {
        let foreground = Target(background: false), background = Target(background: true)
        var key: Key?
        var center: IntPoint?
        var size = 1
        var originalForeground: Swatch?
        var originalBackground: Swatch?
    }

    private enum Swatch: Equatable {
        case ink(CMYKSample)
        case maskColor(RGBA)
    }

    private var pending: [Target] = []
    private var current: Gesture?
    var hasPendingState: Bool { current != nil || !pending.isEmpty }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        current = Gesture()
        sample(e, ctx)
    }
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) { sample(e, ctx) }
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        sample(e, ctx)
        endGesture(ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let current, let center = current.center else { return [] }
        return [.brushOutline(center: center.cgPoint + CGPoint(x: 0.5, y: 0.5), diameter: Double(current.size))]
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
        let job = pending.last { $0.background == background }?.latest
        if forFirstDab { job?.heldForFirstDab = true }
        return job
    }

    /// A manual edit supersedes earlier requests for this swatch and ends a drag that samples to it.
    /// Strokes retain their own reference to the sampled recipe, so replacing the swatch cannot recolor queued paint.
    func replace(_ recipe: PaintInk, background: Bool, _ ctx: any ToolContext) {
        pending.removeAll { target in
            guard target.background == background else { return false }
            target.cancel()
            return true
        }
        if current?.key?.background == background { endGesture(ctx) }
        guard let job = recipe.pending else { ctx.setSampledInk(recipe.stored, background: background); return }
        let target = Target(background: background)
        target.format = ctx.document.inkFormat
        target.profile = ctx.document.cmykProfile
        target.latest = job
        pending.append(target)
        submit(job, to: target, ctx)
    }

    private func submit(_ job: CMYKSampleJob, to target: Target, _ ctx: any ToolContext) {
        if target.worker == nil {
            target.worker = AreaPaintWorker(queue: queue, render: { ($0, $0.value()) }, notify: { [weak self, weak ctx] in
                guard let self, let ctx else { return }
                publish(ctx)
            })
        }
        target.worker?.submit(job)
    }

    func release(_ job: CMYKSampleJob, _ ctx: any ToolContext) {
        job.heldForFirstDab = false
        publish(ctx)
    }

    private func sample(_ e: ToolEvent, _ ctx: any ToolContext) {
        let doc = e.inputDocument(ctx.document)
        guard let gesture = current, doc.bounds.contains(e.pixel), let format = doc.inkFormat else { return }
        let options = (e.input?.options ?? ctx.options).paint
        let isMask = (e.input?.target ?? ctx.paintTarget) == .mask
        let merged = !isMask && options.eyedropperSampleAllLayers
        let raster = doc.activeLayer?.inkRaster
        let mask = isMask ? doc.activeLayer?.mask : nil
        guard merged || (isMask ? mask != nil : raster != nil) else {
            ctx.showMessage(isMask ? "Select a layer mask to sample." : "Choose a CMYK pixel layer.")
            return
        }
        let size = clamp(options.eyedropperSampleSize, 1, 101) | 1
        let rect = IntRect(x: e.pixel.x-size/2, y: e.pixel.y-size/2, width: size, height: size).intersection(doc.bounds)
        let key = Key(revision: ctx.structureRevision, layer: doc.activeLayerID, rect: rect,
                      merged: merged, background: e.modifiers.contains(.option), pointSample: size == 1)
        if gesture.center != e.pixel || gesture.size != size {
            gesture.center = e.pixel
            gesture.size = size
            ctx.invalidateOverlay()
        }
        guard key != gesture.key else { return }
        gesture.key = key
        if let mask {
            // Mask paint uses the interface swatches. This bounded scalar average is ready
            // immediately for an Option-pick followed by a mask brush or fill.
            let gray = Self.maskGray(mask, in: rect)
            set(.maskColor(RGBA(r: gray, g: gray, b: gray)), background: key.background, format: format, ctx)
            return
        }
        let request = Request(key: key, document: doc, raster: raster, format: format)
        let target = key.background ? gesture.background : gesture.foreground
        target.profile = doc.cmykProfile
        target.format = format
        let job = CMYKSampleJob { request.average() }
        target.latest = job
        target.ready = nil
        if !pending.contains(where: { $0 === target }) { pending.append(target) }
        if rect.area > 1 && ctx.supportsDeferredBrushCommit {
            submit(job, to: target, ctx)
        } else {
            target.cancel()
            target.ready = job.value()
            publish(ctx)
        }
    }

    private func publish(_ ctx: any ToolContext, atCommandBoundary: Bool = false) {
        while let target = pending.first, let job = target.latest {
            if let (completed, sample) = target.worker?.takeResult(), completed === job { target.ready = sample }
            guard let ink = target.ready, atCommandBoundary || !job.heldForFirstDab else { break }
            pending.removeFirst()
            target.worker = nil
            guard target.format == ctx.document.inkFormat, target.profile?.digest == ctx.document.cmykProfile?.digest else { continue }
            guard let format = target.format else { continue }
            set(.ink(ink), background: target.background, from: target, format: format, ctx)
        }
    }

    private static func maskGray(_ mask: LayerMask, in rect: IntRect) -> Float {
        let origin = mask.origin
        let overlap = rect.intersection(IntRect(origin: origin, size: mask.size))
        var sum = (rect.area - overlap.area) * Int(mask.defaultValue) * 257
        func accumulate<T: BinaryInteger>(_ pixels: [T], scale: Int) -> Int {
            guard !overlap.isEmpty else { return 0 }
            let stride = mask.size.width
            return pixels.withUnsafeBufferPointer { pixels in
                var total = 0
                for y in overlap.minY..<overlap.maxY {
                    let start = (y - origin.y) * stride + overlap.x - origin.x
                    for i in start..<(start + overlap.width) { total += Int(pixels[i]) }
                }
                return total * scale
            }
        }
        if let words = mask.wordBuffer { sum += accumulate(words.data, scale: 1) }
        else { sum += accumulate(mask.buffer.data, scale: 257) }
        return Float(Double(sum) / (Double(rect.area) * 65535))
    }

    /// `target` is nil for a color sampled inside the event of the press in progress.
    private func set(_ swatch: Swatch, background: Bool, from target: Target? = nil, format: CMYKFormat, _ ctx: any ToolContext) {
        let previous: Swatch
        switch swatch {
        case .ink:
            previous = .ink(background ? ctx.document.backgroundInk ?? .paper(format)
                                       : ctx.document.foregroundInk ?? .black(format))
            guard swatch != previous else { return }
        case .maskColor(let color):
            previous = .maskColor(ctx.storedSwatch(background: background))
            guard color != (background ? ctx.backgroundColor : ctx.foregroundColor) else { return }
        }
        // Capture on the first publication, after earlier queued gestures have published.
        if let current, target.map({ $0 === current.foreground || $0 === current.background }) ?? true {
            if background {
                if current.originalBackground == nil { current.originalBackground = previous }
            } else if current.originalForeground == nil { current.originalForeground = previous }
        }
        switch swatch {
        case .ink(let ink): ctx.setSampledInk(ink, background: background)
        case .maskColor(let color):
            if background { ctx.backgroundColor = color }
            else { ctx.foregroundColor = color }
        }
    }

    private func restore(_ swatch: Swatch, background: Bool, _ ctx: any ToolContext) {
        switch swatch {
        case .ink(let ink): ctx.setSampledInk(ink, background: background)
        case .maskColor(let color): ctx.restoreSwatch(color, background: background)
        }
    }

    private func endGesture(_ ctx: any ToolContext) {
        guard current != nil else { return }
        current = nil
        ctx.invalidateOverlay()
    }

    private func cancelGesture(_ ctx: any ToolContext) {
        guard let gesture = current else { return }
        for target in [gesture.foreground, gesture.background] { target.cancel() }
        pending.removeAll { $0 === gesture.foreground || $0 === gesture.background }
        if let foreground = gesture.originalForeground { restore(foreground, background: false, ctx) }
        if let background = gesture.originalBackground { restore(background, background: true, ctx) }
        endGesture(ctx)
        publish(ctx)
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, current != nil else { return false }
        cancelGesture(ctx)
        return true
    }

    /// Publishes the samples asked for so far. A press goes on, and queued paint keeps the recipe it captured.
    func finishSamples(_ ctx: any ToolContext) {
        for target in pending { target.worker?.drain() }
        publish(ctx, atCommandBoundary: true)
    }

    /// The same for the foreground's samples. Waits for those asked for earlier, which publish first, but for no later one.
    func finishForegroundSample(_ ctx: any ToolContext) {
        guard let last = pending.lastIndex(where: { !$0.background }) else { return }
        for target in pending[...last] { target.worker?.drain() }
        publish(ctx, atCommandBoundary: true)
    }

    func commitPending(_ ctx: any ToolContext) {
        finishSamples(ctx)
        endGesture(ctx)
    }
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if !includeInProgress { commitPending(ctx) }
    }
    func cancelPending(_ ctx: any ToolContext) {
        for target in pending { target.cancel() }
        pending.removeAll()
        cancelGesture(ctx)
    }
}
