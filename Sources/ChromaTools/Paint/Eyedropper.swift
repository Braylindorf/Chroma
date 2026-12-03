import ChromaCore
import CoreGraphics

@MainActor
final class Eyedropper: Tool {
    let id = ToolID.eyedropper
    private var sampling: Sampling?

    private enum Source {
        case image(PaintImage)
        case composite(Document)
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

    var hasPendingState: Bool { sampling != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .eyedropper }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        let options = ctx.options.paint
        let doc = ctx.document
        let source: Source
        if options.eyedropperSampleAllLayers {
            let precise = doc.pixelFormat == .rgba32f || doc.exact16BitEditingUnavailableReason != nil
            source = precise ? .composite(doc) : .image(.buffer(ctx.compositeImage()))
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
                            foreground: ctx.foregroundColor, background: ctx.backgroundColor)
        sample(event, ctx)
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) { sample(event, ctx) }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        sample(event, ctx)
        commitPending(ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let sampling, let center = sampling.center else { return [] }
        return [.brushOutline(center: center.cgPoint + CGPoint(x: 0.5, y: 0.5), diameter: Double(sampling.size))]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        sampling = nil
        ctx.invalidateOverlay()
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let sampling else { return }
        ctx.foregroundColor = sampling.foreground
        ctx.backgroundColor = sampling.background
        commitPending(ctx)
    }

    private func sample(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let active = sampling, active.bounds.contains(event.pixel) else { return }
        let point = event.pixel
        sampling?.center = point
        let offset = active.size / 2
        let rect = IntRect(x: point.x - offset, y: point.y - offset, width: active.size, height: active.size)
            .intersection(active.bounds)
        let color: RGBA
        switch active.source {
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
                    ctx.showMessage("Couldn’t sample the composite: \(error)")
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
        // The swatches observe these colors: write only when the sample changes, not on every drag event.
        if event.modifiers.contains(.option) {
            if ctx.backgroundColor != color { ctx.backgroundColor = color }
        } else if ctx.foregroundColor != color {
            ctx.foregroundColor = color
        }
        ctx.invalidateOverlay()
    }
}
