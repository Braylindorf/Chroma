import ChromaCore
import CoreGraphics
import Synchronization

@MainActor
final class GradientTool: Tool {
    let id = ToolID.gradient
    private var gesture: Gesture?

    @MainActor
    private final class Gesture {
        let destination: PaintDestination
        let origin: CGPoint
        let renderer: Rasterizer
        var pointer: CGPoint
        var endpoint: CGPoint
        var requestedEndpoint: CGPoint?
        var renderedEndpoint: CGPoint?
        var revision: PaintDestination.Revision
        var dirty: IntRect?
        var finishing = false
        var worker: AreaPaintWorker<CGPoint, Preview>?

        init(destination: PaintDestination, origin: CGPoint, paint: GradientPaint, base: Layer) {
            self.destination = destination
            self.origin = origin
            self.pointer = origin
            self.endpoint = origin
            self.revision = destination.initialRevision
            self.renderer = Rasterizer(destination: destination, origin: origin, paint: paint, base: base)
        }

        isolated deinit { worker?.cancel() }
    }

    private struct Preview: Sendable {
        let endpoint: CGPoint
        let result: AreaPaintResult
    }

    private final class Rasterizer: Sendable {
        private struct MetalState {
            var metal: GradientMetal?
            var prepared = false
        }

        let destination: PaintDestination
        let origin: CGPoint
        let paint: GradientPaint
        let base: Layer
        private let state = Mutex(MetalState())

        init(destination: PaintDestination, origin: CGPoint, paint: GradientPaint, base: Layer) {
            self.destination = destination
            self.origin = origin
            self.paint = paint
            self.base = base
        }

        func render(_ endpoint: CGPoint) -> Preview {
            let paint = self.paint
            let axis = GradientAxis(start: origin, end: endpoint, style: paint.style)
            let metalResult = state.withLock { state in
                if !state.prepared {
                    state.metal = GradientMetal(destination: destination, paint: paint)
                    state.prepared = true
                }
                return state.metal?.render(axis, from: base)
            }
            if let result = metalResult {
                return Preview(endpoint: endpoint, result: result)
            }
            let writesEightBit = base.raster?.surface.format == .rgba8 && !destination.isMask
            var layer = base
            let damage = destination.render(into: &layer, in: destination.selectionBounds,
                                            mode: paint.mode, opacity: paint.opacity,
                                            dither: paint.dither ? { paint.ditherOffset($0, $1, axis: axis) } : nil,
                                            color: { x, y in
                                                paint.pixel(x, y, axis: axis, ditherBeforeBlend: !writesEightBit)
                                            })
            return Preview(endpoint: endpoint, result: AreaPaintResult(destination: destination, layer: layer, dirty: damage))
        }
    }

    var hasPendingState: Bool { gesture != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if gesture?.finishing == true { commitPending(ctx) }
        else if hasPendingState { cancelPending(ctx) }
        guard let destination = PaintDestination(ctx, allowsExact16: true), !destination.selectionBounds.isEmpty,
              let layer = ctx.document.activeLayer else { return }
        let doc = ctx.document
        let paint = GradientPaint(ctx.options.paint, foreground: ctx.foregroundColor, background: ctx.backgroundColor,
                                  constrain: doc.constrainInterfaceColor,
                                  exact: destination.original.usesExact16Storage, float32: destination.usesFloat32RGB)
        guard paint.opacity > 0 else { return }
        let g = Gesture(destination: destination, origin: event.location, paint: paint, base: layer)
        if ctx.supportsDeferredBrushCommit && (destination.isMask || destination.selectionBounds.area > 4096) {
            let renderer = g.renderer
            g.worker = AreaPaintWorker(render: { point in
                renderer.render(point)
            }, notify: { [weak self, weak g, weak ctx] in
                guard let self, let g, let ctx else { return }
                self.publish(g, ctx)
            })
        }
        gesture = g
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard gesture?.finishing == false else { return }
        gesture?.pointer = event.location
        preview(event.modifiers, ctx)
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        if gesture?.finishing == false { preview(modifiers, ctx) }
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard let g = gesture, !g.finishing else { return }
        g.pointer = event.location
        // An axis without length puts every pixel on the first stop. A click, or a drag back to its start, draws nothing.
        guard g.pointer != g.origin else { discard(g, ctx); return }
        g.finishing = true
        preview(event.modifiers, ctx)
        if g.renderedEndpoint == g.endpoint { finish(g, ctx) }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let gesture, !gesture.finishing else { return [] }
        return [.line(from: gesture.origin, to: gesture.endpoint, .accent)]
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if gesture?.finishing == true || includeInProgress { commitPending(ctx) }
    }

    func commitPending(_ ctx: any ToolContext) {
        guard let g = gesture, validate(g, ctx) else { return }
        guard g.endpoint != g.origin else { discard(g, ctx); return }
        g.worker?.drain()
        publish(g, ctx)
        finish(g, ctx)
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard let g = gesture else { return }
        if g.finishing {
            commitPending(ctx)
        } else {
            discard(g, ctx)
        }
    }

    private func finish(_ g: Gesture, _ ctx: any ToolContext) {
        guard gesture === g, validate(g, ctx) else { return }
        gesture = nil
        g.worker?.cancel()
        if g.dirty != nil { ctx.commit("Gradient Tool") }
        ctx.invalidateOverlay()
    }

    private func discard(_ g: Gesture, _ ctx: any ToolContext) {
        gesture = nil
        g.worker?.cancel()
        if let dirty = g.dirty { g.destination.restorePreview(ctx, revision: g.revision, dirty: dirty) }
        ctx.invalidateOverlay()
    }

    private func validate(_ g: Gesture, _ ctx: any ToolContext) -> Bool {
        guard g.destination.isCurrent(ctx, revision: g.revision) else {
            discard(g, ctx)
            return false
        }
        return true
    }

    private func publish(_ g: Gesture, _ ctx: any ToolContext) {
        guard gesture === g, let preview = g.worker?.takeResult(), validate(g, ctx) else { return }
        // A render from before the pointer returned to the start must not cover the original pixels again.
        guard g.endpoint != g.origin else { return }
        apply(preview, to: g, ctx)
        if g.finishing, g.renderedEndpoint == g.endpoint { finish(g, ctx) }
    }

    private func apply(_ preview: Preview, to g: Gesture, _ ctx: any ToolContext) {
        g.renderedEndpoint = preview.endpoint
        let result = preview.result
        let damage = g.dirty.union(result.dirty)
        g.dirty = result.dirty
        if let damage {
            ctx.document.updateLayer(g.destination.id) { layer in
                result.image.apply(to: &layer)
                if let revision = g.destination.revision(of: layer) { g.revision = revision }
            }
            ctx.invalidate(damage)
        }
    }

    /// An axis without length paints nothing, so its preview is the original pixels. The worker keeps running for the
    /// rest of the drag.
    private func showOriginal(_ g: Gesture, _ ctx: any ToolContext) {
        g.renderedEndpoint = g.endpoint
        guard let dirty = g.dirty else { return }
        g.dirty = nil
        g.destination.restorePreview(ctx, revision: g.revision, dirty: dirty)
        if let revision = g.destination.revision(of: ctx.document.layer(g.destination.id)) { g.revision = revision }
    }

    private func preview(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        guard let g = gesture, validate(g, ctx) else { return }
        let delta = g.pointer - g.origin
        if modifiers.contains(.shift), delta.length > 0 {
            let step = CGFloat.pi / 4
            let angle = (atan2(delta.y, delta.x) / step).rounded() * step
            g.endpoint = g.origin + CGPoint(x: cos(angle), y: sin(angle)) * delta.length
        } else {
            g.endpoint = g.pointer
        }

        if g.requestedEndpoint != g.endpoint {
            g.requestedEndpoint = g.endpoint
            if g.endpoint == g.origin {
                showOriginal(g, ctx)
            } else if let worker = g.worker {
                worker.submit(g.endpoint)
            } else {
                let result = g.renderer.render(g.endpoint)
                apply(result, to: g, ctx)
            }
        }
        ctx.invalidateOverlay()
    }
}

struct GradientAxis {
    let origin: SIMD2<Float>
    let parallel: SIMD2<Float>
    let perpendicular: SIMD2<Float>
    let style: GradientStyle

    init(start: CGPoint, end: CGPoint, style: GradientStyle) {
        origin = SIMD2(Float(start.x), Float(start.y))
        let delta = end - start
        let length = delta.x * delta.x + delta.y * delta.y
        parallel = length > 0 ? SIMD2(Float(delta.x / length), Float(delta.y / length)) : .zero
        perpendicular = SIMD2(-parallel.y, parallel.x)
        self.style = style
    }

    @inline(__always)
    func location(_ x: Int, _ y: Int) -> Float {
        let p = SIMD2(Float(x) + 0.5, Float(y) + 0.5) - origin
        let u = p.x * parallel.x + p.y * parallel.y
        switch style {
        case .linear: return u
        case .reflected: return abs(u)
        case .radial, .angle, .diamond:
            let v = p.x * perpendicular.x + p.y * perpendicular.y
            switch style {
            case .radial: return (u * u + v * v).squareRoot()
            case .diamond: return abs(u) + abs(v)
            default:
                let turn = atan2(v, u) / (2 * .pi)
                return turn < 0 ? turn + 1 : max(0, turn)
            }
        }
    }
}

struct GradientPaint: Sendable {
    let style: GradientStyle
    let mode: BlendMode
    let opacity: Float
    let reverse: Bool
    let dither: Bool
    let lut: [SIMD4<Float>]
    private let stops: [Gradient.Stop]?
    private let exact: Bool
    private let float32: Bool

    var floatStops: [Gradient.Stop]? { float32 ? stops : nil }

    init(_ options: PaintOptions, foreground: RGBA, background: RGBA, constrain: (RGBA) -> RGBA = { $0 },
         exact: Bool = false, float32: Bool = false) {
        style = options.gradientStyle
        mode = options.gradientBlendMode
        opacity = Float(clamp(options.gradientOpacity, 0, 1))
        reverse = options.gradientReverse
        dither = options.gradientDither
        let gradient: Gradient
        switch options.gradientPreset {
        case .foregroundToBackground: gradient = .twoColor(foreground, background)
        case .foregroundToTransparent: gradient = .twoColor(foreground, foreground.withAlpha(0))
        case .blackToWhite: gradient = .blackWhite
        case .custom:
            gradient = options.customGradient.mappingColors(constrain)
        }
        self.exact = exact
        self.float32 = float32
        stops = exact || float32 ? gradient.stops.sorted { $0.location < $1.location } : nil
        lut = stops == nil ? gradient.lut(count: 2049).map(\.simd) : []
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int, axis: GradientAxis, ditherBeforeBlend: Bool = true) -> SIMD4<Float> {
        let raw = clamp(axis.location(x, y), 0, 1)
        let t = reverse ? 1 - raw : raw
        var color: SIMD4<Float>
        if let stops {
            color = Gradient.color(at: t, sortedStops: stops).simd
        } else {
            let position = t * Float(lut.count - 1)
            let i = Int(position)
            color = lut[i]
            if i < lut.count - 1 { color += (lut[i + 1] - color) * (position - Float(i)) }
        }
        if ditherBeforeBlend && dither && raw > 0 && raw < 1 {
            let noise = (paintNoise(x, y) - 0.5) / (exact ? 65535 : 255)
            for channel in 0..<3 where !float32 || (0...1).contains(color[channel]) {
                color[channel] = clamp(color[channel] + noise, 0, 1)
            }
        }
        return RGBA(color).premultiplied
    }

    // Center the 4×4 Bayer thresholds around zero, in 8-bit levels.
    static let bayer = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

    func ditherOffset(_ x: Int, _ y: Int, axis: GradientAxis) -> Float {
        let t = axis.location(x, y)
        guard t > 0, t < 1 else { return 0 }
        return (Float(Self.bayer[(y & 3) * 4 + (x & 3)]) + 0.5) / 16 - 0.5
    }
}
