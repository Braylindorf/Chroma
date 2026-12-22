import ChromaCore

@MainActor
final class PaintBucket: Tool {
    let id = ToolID.paintBucket
    private var pending: Fill?

    @MainActor
    private final class Fill {
        let destination: PaintDestination
        let paint: RGBA
        var worker: AreaPaintWorker<IntPoint, AreaPaintResult>?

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
        let render: @Sendable (IntPoint) -> AreaPaintResult = { seed in
            var layer = base
            let fill = FloodFill(area: area, selection: destination.selection, seed: seed,
                                 tolerance: Float(clamp(options.fillTolerance, 0, 255)) / 255)
            let mask: GrayBuffer
            let image: PaintImage
            if let exactComposite {
                guard let composite = try? exactComposite(area) else {
                    return AreaPaintResult(destination: destination, layer: layer, dirty: nil)
                }
                image = .raster(composite)
            } else if let regions {
                image = .composite(PaintComposite(size: canvas, sample: regions))
            } else {
                image = destination.original
            }
            if let preciseComposite {
                guard let pixels = try? preciseComposite(area), pixels.count == area.area else {
                    return AreaPaintResult(destination: destination, layer: layer, dirty: nil)
                }
                mask = fill.floatCoverage(pixels, contiguous: options.fillContiguous, antialias: options.fillAntiAlias)
            } else if destination.usesFloat32RGB, case .raster(let raster) = image {
                mask = fill.floatCoverage(raster.readFloatPixels(in: area), contiguous: options.fillContiguous,
                                          antialias: options.fillAntiAlias)
            } else {
                mask = fill.coverage(from: image, contiguous: options.fillContiguous, antialias: options.fillAntiAlias)
            }
            guard !image.failed else { return AreaPaintResult(destination: destination, layer: layer, dirty: nil) }
            let damage = mask.nonZeroBounds().flatMap { bounds in
                destination.render(into: &layer, in: bounds.offset(by: area.origin), mode: options.fillBlendMode,
                                   opacity: opacity) { x, y in
                    color * mask.value(x - area.x, y - area.y)
                }
            }
            return AreaPaintResult(destination: destination, layer: layer, dirty: damage)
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

    private func apply(_ result: AreaPaintResult, destination: PaintDestination, paint: RGBA, _ ctx: any ToolContext) {
        guard let dirty = result.dirty, destination.isCurrent(ctx, revision: destination.initialRevision) else { return }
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
    func coverage(from image: PaintImage, contiguous: Bool, antialias: Bool) -> GrayBuffer {
        // Only the connected runs and their fringe need composite blocks, even when the area is the whole canvas.
        if contiguous, case .composite(let composite) = image {
            let reference = composite.pixel(seed.x, seed.y)
            guard !composite.failed else { return GrayBuffer(size: .zero) }
            return coverage(contiguous: true, antialias: antialias) { x, y in
                ColorMatch.distance(composite.pixel(x + area.x, y + area.y), reference)
            }
        }
        if image.usesExact16Storage {
            let distance = image.matchingDistance(from: seed)
            return coverage(contiguous: contiguous, antialias: antialias) { x, y in
                distance(x + area.x, y + area.y)
            }
        }
        let start = seed - area.origin
        let source = image.read(area)
        let reference = source.pixel(start.x, start.y)
        let exactByteSource = image.hasByteChannels
        let exactReference = exactByteSource ? byteComponents(reference) : .zero
        return source.data.withUnsafeBufferPointer { pixels in
            coverage(contiguous: contiguous, antialias: antialias) { x, y in
                let pixel = readPaintPixel(pixels, (y * area.width + x) * 4)
                let difference = ColorMatch.distance(pixel, reference)
                // A half-float read can push a byte-exact tolerance boundary either way.
                if exactByteSource && difference > 0 && abs(difference - tolerance) <= 1 / 1024 {
                    let exact = byteComponents(pixel) &- exactReference
                    return Float(max(abs(exact.x), abs(exact.y), abs(exact.z), abs(exact.w))) / (255 * 255)
                }
                return difference
            }
        }
    }

    func floatCoverage(_ pixels: [SIMD4<Float>], contiguous: Bool, antialias: Bool) -> GrayBuffer {
        let start = seed - area.origin
        let width = area.width
        let reference = pixels[start.y * width + start.x]
        return pixels.withUnsafeBufferPointer { pixels in
            coverage(contiguous: contiguous, antialias: antialias) { x, y in
                ColorMatch.distance(pixels[y * width + x], reference)
            }
        }
    }

    func coverage(contiguous: Bool, antialias: Bool, distance: (Int, Int) -> Float) -> GrayBuffer {
        let start = seed - area.origin
        let width = area.width, height = area.height
        let feather = max(4 / Float(255), tolerance / 4)
        var mask = GrayBuffer(size: area.size)
        mask.data.withUnsafeMutableBufferPointer { coverage in
            func selected(_ x: Int, _ y: Int) -> Bool {
                (selection?[x + area.x, y + area.y] ?? 255) != 0
            }
            func edge(_ delta: Float) -> UInt8 {
                guard antialias else { return 0 }
                return UInt8(clamp(1 - (delta - tolerance) / feather, 0, 1) * 254)
            }
            guard contiguous else {
                for y in 0..<height {
                    for x in 0..<width where selected(x, y) {
                        let delta = distance(x, y)
                        coverage[y * width + x] = delta <= tolerance ? 255 : edge(delta)
                    }
                }
                return
            }

            // 254 marks a tested outside pixel until the antialias pass.
            func match(_ x: Int, _ y: Int) -> Bool {
                let i = y * width + x
                guard coverage[i] == 0 else { return false }
                guard selected(x, y), distance(x, y) <= tolerance else {
                    coverage[i] = 254
                    return false
                }
                coverage[i] = 255
                return true
            }
            ConnectedPaintRegion.visit(from: start, in: IntRect(size: area.size), match: match)
            for y in 0..<height {
                for x in 0..<width where coverage[y * width + x] == 254 {
                    coverage[y * width + x] = antialias && selected(x, y) ? edge(distance(x, y)) : 0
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
