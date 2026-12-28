// CONTRACT. Keep this representative of a real canvas frame.
import ChromaCore
import CoreGraphics
import Metal

extension Compositor {
    /// Does exactly the GPU work the canvas performs for one frame showing `document` through
    /// `viewport` in a view of `viewSize` points at `backingScale`, then waits for it to finish.
    /// `dirty` is the changed document region since the previous call (nil = unknown/everything).
    /// Benchmarks and tests use this to measure zoom- and viewport-dependent rendering.
    ///
    /// Progressive canvases: when the canvas shows a coarser or partial image first and refines it over
    /// later frames, this call does exactly one such frame's work (including any refinement work the
    /// canvas would submit with it) and returns; it must not wait for refinement the canvas would not
    /// wait for. `renderViewportFramesUntilRefined` measures the time to the final image.
    public func renderViewportFrame(_ document: Document, viewport: Viewport, viewSize: CGSize,
                                    backingScale: CGFloat = 2, dirty: IntRect?) throws {
        try renderViewportFrame(document, viewport: viewport, viewSize: viewSize, backingScale: backingScale,
                                dirty: dirty, transform: nil)
    }

    /// The same offscreen canvas frame with a transient Free Transform sample.
    public func renderViewportFrame(_ document: Document, viewport: Viewport, viewSize: CGSize,
                                    backingScale: CGFloat = 2, dirty: IntRect?, transform: TransformPreview?) throws {
        benchmarkFrameIsFinal = false
        let drawableSize = CGSize(width: viewSize.width * backingScale, height: viewSize.height * backingScale)
        let size = IntSize(width: max(1, Int(drawableSize.width.rounded())), height: max(1, Int(drawableSize.height.rounded())))
        let selected = CanvasTarget.covering(document.bounds, viewport: viewport, viewSize: viewSize, drawableSize: drawableSize)
        let frame = try benchmarkCanvas.prepare(document, dirty: dirty, selection: document.selection,
                                               pixelFormat: .rgba16Float, target: selected, viewport: viewport,
                                               viewSize: viewSize, transform: transform, using: self)
        if benchmarkDrawable?.width != size.width || benchmarkDrawable?.height != size.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                width: size.width, height: size.height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            benchmarkDrawable = context.device.makeTexture(descriptor: descriptor)
        }
        guard let texture = benchmarkDrawable else { throw RenderError.textureAllocation(size) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let pasteboard = RGBA(white: 0.16).premultiplied
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(pasteboard.x), green: Double(pasteboard.y),
                                                           blue: Double(pasteboard.z), alpha: 1)
        let command = try context.makeFrameCommand(label: "Chroma offscreen canvas",
                                                   measureResidency: benchmarkCapture?.profilesResidency == true)
        guard encodeCanvasFrame(frame, into: pass, command: command, viewport: viewport, viewSize: viewSize,
                                drawableSize: size, pasteboard: pasteboard, displaysGrid: true,
                                transformStyle: .benchmark) else {
            throw RenderError.commandFailure(nil)
        }
        if let frame, let edges = frame.edges, let pipeline = frame.antsPipeline,
           let geometry = CanvasAntsGeometry(edges: edges, viewport: viewport, viewSize: viewSize, drawableSize: size) {
            let sample = CanvasAntsSample(edges: edges, geometry: geometry, viewport: viewport, phase: 0)
            if benchmarkAntsSample != sample {
                let crop = geometry.pixels.size
                if benchmarkAntsDrawable?.width != crop.width || benchmarkAntsDrawable?.height != crop.height {
                    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                        width: crop.width, height: crop.height, mipmapped: false)
                    descriptor.usage = .renderTarget
                    descriptor.storageMode = .private
                    benchmarkAntsDrawable = context.device.makeTexture(descriptor: descriptor)
                }
                guard let drawable = benchmarkAntsDrawable else { throw RenderError.textureAllocation(crop) }
                guard encodeCanvasAnts(edges, into: canvasAntsPass(drawable), command: command, pipeline: pipeline,
                                       geometry: geometry, viewport: viewport, viewSize: viewSize, drawableSize: size,
                                       documentSize: frame.documentSize, phase: sample.phase) else {
                    throw RenderError.commandFailure(nil)
                }
                benchmarkAntsSample = sample
            }
        } else {
            benchmarkAntsSample = nil
            benchmarkAntsDrawable = nil
        }
        if let capture = benchmarkCapture {
            capture.track(command)
            try command.complete { capture.submitted = .now }
        } else {
            try command.complete()
        }
        benchmarkFrameIsFinal = frame?.isFinal == true
    }

    /// Keeps drawing frames of an unchanged document through `viewport`, as the canvas does while it
    /// refines progressively, until the displayed image is final (full detail for the selected level,
    /// nothing pending). Returns the number of frames drawn, including the first.
    public func renderViewportFramesUntilRefined(_ document: Document, viewport: Viewport, viewSize: CGSize,
                                                 backingScale: CGFloat = 2, dirty: IntRect?,
                                                 maxFrames: Int = 240) throws -> Int {
        var frames = 0
        var pending = dirty
        repeat {
            try renderViewportFrame(document, viewport: viewport, viewSize: viewSize, backingScale: backingScale,
                                    dirty: pending)
            pending = IntRect(x: 0, y: 0, width: 0, height: 0)
            frames += 1
        } while !benchmarkFrameIsFinal && frames < maxFrames
        return frames
    }
}

/// Measurements for the GPU submissions made by one offscreen canvas frame.
public struct ViewportFrameMeasurement {
    /// CPU wall time from starting viewport preparation through submitting the final drawable pass.
    public let encodeSubmitMilliseconds: Double
    /// Sum of GPU execution times reported for commands submitted in the frame.
    public let gpuMilliseconds: Double
    /// Largest total residency membership submitted this frame, in bytes. Legacy reports zero.
    public let residentBytes: UInt64
    public let isFinal: Bool
    public let residency: ResidencyTiming
    /// Texture bytes allocated for transient composite and effect work in this frame.
    let scratchTextureBytes: Int
}

final class ViewportFrameCapture {
    let start = ContinuousClock.now
    let profilesResidency: Bool
    var submitted: ContinuousClock.Instant?
    var commands: [FrameCommand] = []
    var scratchTextureBytes = 0
    var checkpointRebuilds = 0

    init(profilesResidency: Bool) { self.profilesResidency = profilesResidency }

    func track(_ command: FrameCommand) {
        command.measureResidency()
        commands.append(command)
    }
}

extension Compositor {
    /// Runs the offscreen canvas benchmark and collects per-frame CPU and GPU measurements.
    public func measureViewportFrame(_ document: Document, viewport: Viewport, viewSize: CGSize,
                                     dirty: IntRect?, profileResidency: Bool = false) throws -> ViewportFrameMeasurement {
        let capture = ViewportFrameCapture(profilesResidency: profileResidency)
        benchmarkCapture = capture
        defer { benchmarkCapture = nil }
        try renderViewportFrame(document, viewport: viewport, viewSize: viewSize, dirty: dirty)
        var gpuMilliseconds = 0.0
        var bytes: UInt64 = 0
        var residency = ResidencyTiming()
        for command in capture.commands {
            try command.waitUntilCompleted()
            gpuMilliseconds += (command.gpuSeconds ?? 0) * 1_000
            bytes = max(bytes, command.residentBytes)
            if let timing = command.residencyTiming { residency.add(timing) }
        }
        let elapsed = capture.start.duration(to: capture.submitted ?? .now).components
        return ViewportFrameMeasurement(
            encodeSubmitMilliseconds: Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15,
            gpuMilliseconds: gpuMilliseconds, residentBytes: bytes, isFinal: benchmarkFrameIsFinal, residency: residency,
            scratchTextureBytes: capture.scratchTextureBytes)
    }
}
