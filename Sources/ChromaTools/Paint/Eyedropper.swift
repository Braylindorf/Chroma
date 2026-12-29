import ChromaCore
import CoreGraphics
import Dispatch

@MainActor
final class Eyedropper: Tool {
    let id = ToolID.eyedropper
    private var sampling: Sampling?
    /// The composite samples of the last press. They can finish after the button is up.
    private var samples: CompositeSamples?

    private enum Source {
        case image(PaintImage)
        /// Read inside the event, in a context without a worker's sampler.
        case composite(Document)
        case samples(CompositeSamples)
    }

    private struct Sampling {
        let source: Source
        let bounds: IntRect
        let size: Int
        let foreground: RGBA
        let background: RGBA
        var center: IntPoint?
        var compositeColor: RGBA?
    }

    /// Composites the sample squares of one press on a worker. Each swatch has its own requests, so ⌥ pressed during a
    /// drag leaves the last color sampled for the other swatch alone.
    @MainActor
    private final class CompositeSamples {
        struct Request: Equatable {
            let point: IntPoint
            let rect: IntRect
            /// The writes to the swatch by anything but this press, when the sample was asked for.
            let otherWrites: Int
        }
        typealias Worker = AreaPaintWorker<Request, (request: Request, color: Result<RGBA?, any Error>)>

        final class Target {
            let isBackground: Bool
            var worker: Worker?
            var requested: Request?
            var isWaiting = false
            var writes = 0

            init(isBackground: Bool) { self.isBackground = isBackground }

            @MainActor func otherWrites(_ ctx: any ToolContext) -> Int {
                ctx.swatchRevision(background: isBackground) - writes
            }
        }

        let targets = [Target(isBackground: false), Target(isBackground: true)]
        var isWaiting: Bool { targets.contains { $0.isWaiting } }

        init(sampler: @escaping @Sendable (IntRect) throws -> RGBA?, publish: @escaping @MainActor (CompositeSamples) -> Void) {
            let queue = DispatchQueue(label: "Chroma eyedropper samples", qos: .userInitiated)
            for target in targets {
                target.worker = Worker(queue: queue, render: { request in
                    (request, Result { try sampler(request.rect) })
                }, notify: { [weak self] in
                    if let self { publish(self) }
                })
            }
        }

        isolated deinit { cancel() }

        func cancel() { for target in targets { target.worker?.cancel() } }
    }

    var hasPendingState: Bool { sampling != nil || samples != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .eyedropper }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        // Escape returns to the colors at this press, so an earlier sample has to be in its swatch first.
        if hasPendingState { commitPending(ctx) }
        ctx.finishReleasedPaint()
        let options = ctx.options.paint
        let doc = ctx.document
        let source: Source
        if options.eyedropperSampleAllLayers {
            if let sampler = ctx.compositeColorSampler(for: doc) {
                let samples = CompositeSamples(sampler: sampler, publish: { [weak self, weak ctx] samples in
                    guard let self, let ctx, self.samples === samples else { return }
                    publish(ctx)
                })
                self.samples = samples
                source = .samples(samples)
            } else {
                source = .composite(doc)
            }
        } else if let layer = doc.activeLayer {
            if ctx.paintTarget == .mask, let mask = layer.mask {
                source = .image(.mask(mask))
            } else if let raster = layer.raster {
                source = .image(.raster(raster))
            } else {
                ctx.showMessage("Select a layer with pixels to sample.")
                return
            }
        } else {
            ctx.showMessage("Select a layer to sample.")
            return
        }
        sampling = Sampling(source: source, bounds: doc.bounds, size: clamp(options.eyedropperSampleSize, 1, 101) | 1,
                            foreground: ctx.storedSwatch(background: false), background: ctx.storedSwatch(background: true))
        sample(event, ctx)
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) { sample(event, ctx) }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        sample(event, ctx)
        endPress(ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let sampling, let center = sampling.center else { return [] }
        return [.brushOutline(center: center.cgPoint + CGPoint(x: 0.5, y: 0.5), diameter: Double(sampling.size))]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, sampling != nil else { return false }
        cancelPending(ctx)
        return true
    }

    /// Publishes the samples asked for so far. A press goes on.
    func finishSamples(_ ctx: any ToolContext) {
        guard let samples, samples.isWaiting else { return }
        for target in samples.targets { target.worker?.drain() }
        publish(ctx)
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) { finishSamples(ctx) }

    func commitPending(_ ctx: any ToolContext) {
        finishSamples(ctx)
        endPress(ctx)
    }

    /// A released sample is a finished choice, so only a press in progress goes back to the colors before it.
    func cancelPending(_ ctx: any ToolContext) {
        guard let sampling else { commitPending(ctx); return }
        samples?.cancel()
        samples = nil
        for (color, background) in [(sampling.foreground, false), (sampling.background, true)]
        where ctx.storedSwatch(background: background) != color {
            ctx.restoreSwatch(color, background: background)
        }
        endPress(ctx)
    }

    private func endPress(_ ctx: any ToolContext) {
        sampling = nil
        if samples?.isWaiting == false { samples = nil }
        ctx.invalidateOverlay()
    }

    private func request(_ rect: IntRect, at point: IntPoint, background: Bool, _ samples: CompositeSamples, _ ctx: any ToolContext) {
        guard let target = samples.targets.first(where: { $0.isBackground == background }) else { return }
        let request = CompositeSamples.Request(point: point, rect: rect, otherWrites: target.otherWrites(ctx))
        guard request != target.requested else { return }
        target.requested = request
        target.isWaiting = true
        target.worker?.submit(request)
    }

    private func publish(_ ctx: any ToolContext) {
        guard let samples else { return }
        for target in samples.targets {
            guard let (request, result) = target.worker?.takeResult() else { continue }
            if request == target.requested { target.isWaiting = false }
            // The person set this swatch after the sample was asked for.
            guard request.otherWrites == target.otherWrites(ctx) else { continue }
            switch result {
            case .success(let color):
                guard let color else { continue }
                let revision = ctx.swatchRevision(background: target.isBackground)
                set(color, background: target.isBackground, ctx)
                target.writes += ctx.swatchRevision(background: target.isBackground) - revision
            case .failure(let error):
                reportFailure(error, ctx)
            }
        }
        if sampling == nil, !samples.isWaiting { self.samples = nil }
    }

    private func reportFailure(_ error: any Error, _ ctx: any ToolContext) {
        ctx.showMessage("Couldn’t sample the composite: \(error)")
    }

    /// The swatches observe these colors: write only when the sample changes, not on every drag event.
    private func set(_ color: RGBA, background: Bool, _ ctx: any ToolContext) {
        if background {
            if ctx.backgroundColor != color { ctx.backgroundColor = color }
        } else if ctx.foregroundColor != color {
            ctx.foregroundColor = color
        }
    }

    private func sample(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let active = sampling, active.bounds.contains(event.pixel) else { return }
        let point = event.pixel
        sampling?.center = point
        let offset = active.size / 2
        let rect = IntRect(x: point.x - offset, y: point.y - offset, width: active.size, height: active.size)
            .intersection(active.bounds)
        let background = event.modifiers.contains(.option)
        let color: RGBA
        switch active.source {
        case .samples(let samples):
            request(rect, at: point, background: background, samples, ctx)
            ctx.invalidateOverlay()
            return
        case .composite(let snapshot):
            if active.center == point, let previous = active.compositeColor {
                color = previous
            } else {
                sampling?.compositeColor = nil
                do {
                    guard let sampled = try ctx.sampleCompositeColor(snapshot, in: rect) else { return }
                    color = sampled
                    sampling?.compositeColor = sampled
                } catch {
                    reportFailure(error, ctx)
                    return
                }
            }
        case .image(let image):
            if case .raster(let raster) = image, let codes = raster.meanExact16Pixel(in: rect) {
                color = RGBA(SIMD4<Float>(codes / 65535))
            } else if case .raster(let raster) = image, raster.surface.format == .rgba32f {
                let sum = raster.readFloatPixels(in: rect).reduce(SIMD4<Double>.zero) { $0 + SIMD4<Double>($1) }
                color = sum.w > 0
                    ? RGBA(r: Float(sum.x / sum.w), g: Float(sum.y / sum.w), b: Float(sum.z / sum.w),
                           a: Float(sum.w / Double(rect.area)))
                    : .clear
            } else {
                let pixels = image.read(rect)
                let sum = pixels.data.withUnsafeBufferPointer { pixels in
                    var sum = SIMD4<Float>.zero
                    for index in stride(from: 0, to: pixels.count, by: 4) {
                        sum += readPaintPixel(pixels, index)
                    }
                    return sum
                }
                color = RGBA(premultiplied: sum / Float(rect.area))
            }
        }
        set(color, background: background, ctx)
        ctx.invalidateOverlay()
    }
}
