import ChromaCore
import Metal
import QuartzCore
import Synchronization

/// The worker acquires drawables from this layer. Geometry and other layer
/// configuration remain on the main actor.
struct CanvasDrawableSurface: @unchecked Sendable {
    let layer: CAMetalLayer
}

/// One request for a known paint frame. Only the acquisition queue touches the drawable
/// until the submission worker takes it. Abandoning the request releases an unused buffer.
final class CanvasPaintBuffer: @unchecked Sendable {
    private let queue: DispatchQueue
    private var drawable: CAMetalDrawable?

    init(queue: DispatchQueue, surface: CanvasDrawableSurface,
         ready: @escaping @MainActor @Sendable (CanvasPaintBuffer) -> Void) {
        self.queue = queue
        queue.async { [weak self] in
            guard let self else { return }
            drawable = surface.layer.nextDrawable()
            Task { @MainActor [weak self] in
                if let self { ready(self) }
            }
        }
    }

    /// Only called from the separate serial submission worker. A nil result follows
    /// the normal failed submission path, without requesting a second drawable.
    func take(for surface: CanvasDrawableSurface) -> CAMetalDrawable? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return queue.sync {
            defer { drawable = nil }
            return drawable?.layer === surface.layer ? drawable : nil
        }
    }
}

/// A visible overlay can consume the last draw's feedback on its next timer
/// tick. That avoids waking the main actor just to clear its in-flight flag.
final class CanvasAntsFeedback: Sendable {
    private enum State: UInt8 { case pending, rendered, failed }
    private let state = Atomic(State.pending.rawValue)

    var didRender: Bool? {
        let value = state.load(ordering: .acquiring)
        return value == State.pending.rawValue ? nil : value == State.rendered.rawValue
    }

    func reset() { state.store(State.pending.rawValue, ordering: .relaxed) }

    func complete(didRender: Bool) {
        state.store((didRender ? State.rendered : State.failed).rawValue, ordering: .releasing)
    }
}

struct CanvasAntsDraw: Sendable {
    let surface: CanvasDrawableSurface
    let frame: CanvasFrame
    let sample: CanvasAntsSample
    let viewSize: CGSize
    let drawableSize: IntSize
    let generation: UInt64
    let revealsLayer: Bool
    let feedback: CanvasAntsFeedback

    enum Outcome { case skipped, encoded, failed }

    /// `.failed` means a pass may already target an acquired drawable that won't be presented; the
    /// caller must not commit that command (on Metal 4 the drawable has no residency or display wait).
    func encode(on command: FrameCommand) -> Outcome {
        guard let edges = frame.edges, let pipeline = frame.antsPipeline,
              let drawable = surface.layer.nextDrawable() else { return .skipped }
        guard encodeCanvasAnts(edges, into: canvasAntsPass(drawable.texture), command: command, pipeline: pipeline,
                               geometry: sample.geometry, viewport: sample.viewport, viewSize: viewSize,
                               drawableSize: drawableSize, documentSize: frame.documentSize, phase: sample.phase)
        else { return .failed }
        command.present(drawable, residency: surface.layer.residencySet)
        return .encoded
    }
}

struct CanvasDraw: Sendable {
    let surface: CanvasDrawableSurface
    var paintBuffer: CanvasPaintBuffer?
    let frame: CanvasFrame?
    let viewport: Viewport
    let viewSize: CGSize
    /// The drawable size read together with `viewSize` on the main actor. A drawable acquired later at
    /// another size (live resize) is dropped so the frame is never mapped with mismatched geometry.
    let drawableSize: IntSize
    let pasteboard: SIMD4<Float>
    let displaysGrid: Bool
    let ants: CanvasAntsDraw?
    var transformStyle: CanvasTransformStyle?
    var exposureGain: Float = 1
}

/// Runs on the same serial executor that prepares the sampled textures.
final class CanvasPresentation: @unchecked Sendable {
    private let pass = MTLRenderPassDescriptor()

    func submit(_ draw: CanvasDraw, context: MetalContext, isVisible: () -> Bool,
                onPresented: (@Sendable (Double) -> Void)? = nil,
                completed: @escaping @Sendable (FrameCompletion, Bool) -> Void) -> Bool {
        guard isVisible() else { return false }
        let next = if let buffer = draw.paintBuffer { buffer.take(for: draw.surface) } else { draw.surface.layer.nextDrawable() }
        guard let drawable = next, isVisible(),
              let command = try? context.makeFrameCommand(label: "Chroma canvas presentation") else { return false }
        let attachment = pass.colorAttachments[0]!
        attachment.texture = drawable.texture
        defer { attachment.texture = nil }
        attachment.loadAction = .clear
        attachment.storeAction = .store
        let pb = draw.pasteboard
        attachment.clearColor = MTLClearColor(red: Double(pb.x), green: Double(pb.y), blue: Double(pb.z), alpha: 1)
        let size = IntSize(width: drawable.texture.width, height: drawable.texture.height)
        guard size == draw.drawableSize else { return false }
        guard encodeCanvasFrame(draw.frame, into: pass, command: command, viewport: draw.viewport,
                                viewSize: draw.viewSize, drawableSize: size, pasteboard: pb, displaysGrid: draw.displaysGrid,
                                transformStyle: draw.transformStyle, exposureGain: draw.exposureGain)
        else { return false }
        let ants = draw.ants
        var antsEncoded = false
        if let ants, ants.drawableSize == size {
            switch ants.encode(on: command) {
            case .encoded: antsEncoded = true
            case .skipped: break
            case .failed: return false
            }
        }
        guard isVisible() else { return false }
        if let onPresented {
            drawable.addPresentedHandler { drawable in
                onPresented(drawable.presentedTime)
            }
        }
        command.present(drawable, residency: draw.surface.layer.residencySet)
        let antsDrawn = antsEncoded
        command.commit { completed($0, antsDrawn) }
        return true
    }
}
