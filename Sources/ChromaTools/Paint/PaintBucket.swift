import ChromaCore
import simd

@MainActor
final class PaintBucket: Tool {
    let id = ToolID.paintBucket
    private var pending: Fill?

    private enum Edit: Sendable {
        case compositeFailure
        case rendered(AreaPaintResult)
    }

    @MainActor
    private final class Fill {
        let destination: PaintDestination
        let paint: RGBA
        var worker: AreaPaintWorker<IntPoint, Edit>?

        init(destination: PaintDestination, paint: RGBA) {
            self.destination = destination
            self.paint = paint
        }
        isolated deinit { worker?.cancel() }
    }

    var hasPendingState: Bool { pending != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        commitPending(ctx)
        let floatDocument = ctx.document.colorMode == .rgb && ctx.document.pixelFormat == .rgba32f
        let exactDocument = !floatDocument && ctx.document.exact16BitEditingUnavailableReason != nil
        if exactDocument || floatDocument { ctx.finishReleasedPaint() }
        let options = ctx.options.paint
        let opacity = Float(clamp(options.fillOpacity, 0, 1))
        guard opacity > 0, let destination = PaintDestination(ctx, allowsExact16: true),
              let base = ctx.document.activeLayer else { return }
        let area = destination.selectionBounds
        let point = event.pixel
        guard area.contains(point), (destination.selection?[point.x, point.y] ?? 255) != 0 else { return }
        let paint = ctx.foregroundColor
        let color = paint.premultiplied
        guard color.w > 0 else { return }
        let merged = options.fillSampleAllLayers && !destination.isMask
        let exactComposite = merged && exactDocument ? ctx.exactCompositeSource() : nil
        if merged && exactDocument && exactComposite == nil {
            ctx.showMessage(ctx.document.exactCompositeReason ?? "Exact 16-bit composite sampling is unavailable.")
            return
        }
        let preciseComposite = merged && floatDocument ? ctx.contentAwareCompositeSource() : nil
        let regions = merged && !exactDocument && !floatDocument ? ctx.paintCompositeRegions() : nil
        let canvas = ctx.document.size
        let render: @Sendable (IntPoint) -> Edit = { seed in
            var layer = base
            let fill = FloodFill(area: area, selection: destination.selection, seed: seed,
                                 tolerance: Float(clamp(options.fillTolerance, 0, 255)) / 255)
            let mask: FloodCoverage
            let image: PaintImage
            if let exactComposite {
                guard let composite = try? exactComposite(area) else { return .compositeFailure }
                image = .raster(composite)
            } else if let regions {
                image = .composite(PaintComposite(size: canvas, sample: regions))
            } else {
                image = destination.original
            }
            if let preciseComposite {
                guard let coverage = fill.preciseCoverage(sample: preciseComposite, contiguous: options.fillContiguous,
                                                          antialias: options.fillAntiAlias) else { return .compositeFailure }
                mask = coverage
            } else {
                mask = fill.coverage(from: image, contiguous: options.fillContiguous, antialias: options.fillAntiAlias)
            }
            guard !image.failed else { return .compositeFailure }
            let damage = mask.nonZeroBounds().flatMap { bounds in
                destination.render(into: &layer, in: bounds.offset(by: area.origin), mode: options.fillBlendMode,
                                   opacity: opacity) { x, y in
                    color * mask.value(x - area.x, y - area.y)
                }
            }
            return .rendered(AreaPaintResult(destination: destination, layer: layer, dirty: damage))
        }
        if ctx.supportsDeferredBrushCommit && (merged || destination.isMask || area.area > 4096) {
            let fill = Fill(destination: destination, paint: paint)
            fill.worker = AreaPaintWorker(render: render, notify: { [weak self, weak fill, weak ctx] in
                guard let self, let fill, let ctx else { return }
                self.publish(fill, ctx)
            })
            pending = fill
            fill.worker?.submit(point)
        } else {
            apply(render(point), destination: destination, paint: paint, ctx)
        }
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) { commitPending(ctx) }

    func commitPending(_ ctx: any ToolContext) {
        guard let pending else { return }
        guard pending.destination.isCurrent(ctx, revision: pending.destination.initialRevision) else {
            self.pending = nil
            return
        }
        pending.worker?.drain()
        publish(pending, ctx)
    }

    func cancelPending(_ ctx: any ToolContext) { commitPending(ctx) }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, pending != nil else { return false }
        pending = nil
        return true
    }

    private func publish(_ fill: Fill, _ ctx: any ToolContext) {
        guard pending === fill, let result = fill.worker?.takeResult() else { return }
        pending = nil
        apply(result, destination: fill.destination, paint: fill.paint, ctx)
    }

    private func apply(_ edit: Edit, destination: PaintDestination, paint: RGBA, _ ctx: any ToolContext) {
        guard destination.isCurrent(ctx, revision: destination.initialRevision) else { return }
        guard case .rendered(let result) = edit else {
            ctx.showMessage("Couldn’t sample the composite for the Paint Bucket.")
            return
        }
        guard let dirty = result.dirty else { return }
        ctx.document.updateLayer(destination.id) { result.image.apply(to: &$0) }
        ctx.invalidate(dirty)
        ctx.commit("Paint Bucket Tool", painting: .color(paint))
    }
}

/// A run-based flood keeps the frontier small even when a 4K fill spans the canvas.
struct FloodFill {
    let area: IntRect
    let selection: GrayBuffer?
    let seed: IntPoint
    let tolerance: Float

    func preciseCoverage(sample: @escaping ContentAwareSampler, contiguous: Bool, antialias: Bool) -> FloodCoverage? {
        // A scanline flood can alternate between two tile rows. Evicting the start of a wide
        // row before the next run would send each tile back to the compositor on every line.
        let columns = (area.maxX - 1) / Tile.size - area.minX / Tile.size + 1
        let samples = Exact16CompositeSamples(bounds: area, capacity: 2 * columns, sample: sample)
        let reference = samples.pixel(seed.x, seed.y)
        guard !samples.failed else { return nil }
        let mask = coverage(contiguous: contiguous, antialias: antialias, shouldContinue: { !samples.failed }) { x, y in
            ColorMatch.distance(samples.pixel(x + area.x, y + area.y), reference)
        }
        return samples.failed ? nil : mask
    }

    func coverage(from image: PaintImage, contiguous: Bool, antialias: Bool) -> FloodCoverage {
        if image.hasByteChannels {
            // Preserve the byte-exact tolerance boundary and the half-float fringe used for byte layers.
            let tiles: PaintTileReader? = if case .raster(let raster) = image { PaintTileReader(raster) } else { nil }
            func sample(_ x: Int, _ y: Int) -> SIMD4<Float> {
                simd_float(simd_half(tiles?.pixel(x, y) ?? image.pixel(x, y)))
            }
            let reference = sample(seed.x, seed.y)
            let exactReference = byteComponents(reference)
            return coverage(contiguous: contiguous, antialias: antialias) { x, y in
                let pixel = sample(x + area.x, y + area.y)
                let difference = ColorMatch.distance(pixel, reference)
                if difference > 0 && abs(difference - tolerance) <= 1 / 1024 {
                    let exact = byteComponents(pixel) &- exactReference
                    return Float(max(abs(exact.x), abs(exact.y), abs(exact.z), abs(exact.w))) / (255 * 255)
                }
                return difference
            }
        }
        let distance = image.matchingDistance(from: seed)
        guard !image.failed else { return FloodCoverage(size: .zero) }
        return coverage(contiguous: contiguous, antialias: antialias, shouldContinue: { !image.failed }) { x, y in
            distance(x + area.x, y + area.y)
        }
    }

    func coverage(contiguous: Bool, antialias: Bool, shouldContinue: () -> Bool = { true },
                  distance: (Int, Int) -> Float) -> FloodCoverage {
        let mask = FloodCoverage(size: area.size)
        let matcher = ColorMatch(tolerance: tolerance, antialias: antialias)
        func value(_ x: Int, _ y: Int) -> UInt8 {
            guard (selection?[x + area.x, y + area.y] ?? 255) != 0 else { return 0 }
            let delta = distance(x, y)
            if delta <= tolerance { return 255 }
            return antialias && delta.isFinite ? UInt8(matcher.weight(distance: delta) * 254) : 0
        }

        if contiguous {
            ConnectedPaintRegion.visit(from: seed - area.origin, in: IntRect(size: area.size), shouldContinue: shouldContinue) { x, y in
                guard !mask.isTested(x, y) else { return false }
                // Remember a pixel outside the fill too. Every run beside it would sample it again.
                let coverage = value(x, y)
                mask.mark(x, y, coverage)
                return coverage == 255
            }
        } else {
            for y in 0..<area.height {
                guard shouldContinue() else { break }
                for x in 0..<area.width {
                    let coverage = value(x, y)
                    if coverage != 0 { mask.mark(x, y, coverage) }
                }
            }
        }
        return mask
    }

    @inline(__always)
    private func byteComponents(_ pixel: SIMD4<Float>) -> SIMD4<Int32> {
        let bytes = unsafeBitCast(PixelConversion.packRGBA8(pixel), to: SIMD4<UInt8>.self)
        let alpha = Int32(bytes.w)
        return SIMD4(Int32(bytes.x) * alpha, Int32(bytes.y) * alpha, Int32(bytes.z) * alpha, 255 * alpha)
    }
}
