import ChromaCore
import Metal

/// Bounded Float32 process-ink accumulation. Zero-alpha source inks are deliberately invisible.
struct CMYKComposite {
    let ink: any MTLTexture
    let alpha: any MTLTexture
    private let pipeline: any MTLComputePipelineState

    init(size: IntSize, context: MetalContext) throws {
        ink = try context.makeTexture(width: size.width, height: size.height, format: .rgba32Float)
        alpha = try context.makeTexture(width: size.width, height: size.height, format: .r32Float)
        pipeline = try context.computePipeline("compositeCMYKNormal")
    }

    /// Composite a tile-aligned source into the scratch planes. `first` discards the previous contents.
    func composite(_ tile: CMYKTileBinding, opacity: Float, first: Bool, command: FrameCommand) throws {
        try draw(ink: tile.ink.texture, alpha: tile.alpha.texture, source: .zero, destination: .zero,
                 size: IntSize(width: ink.width, height: ink.height), opacity: opacity, first: first, associated: false,
                 mask: nil, maskOrigin: .zero, outside: 1, command: command,
                 inkLease: tile.ink.residency, alphaLease: tile.alpha.residency)
    }

    func clear(context: MetalContext, command: FrameCommand) throws {
        let state = try context.computePipeline("clearCMYK")
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        encoder.setComputePipelineState(state)
        encoder.setTexture(ink, index: 0)
        encoder.setTexture(alpha, index: 1)
        dispatch(encoder, pipeline: state, size: IntSize(width: ink.width, height: ink.height))
        encoder.textureBarrier()
        encoder.endEncoding()
    }

    private struct Parameters {
        var src, dst, maskOrigin: SIMD2<Int32>
        var opacity, outside: Float
        var first, associated, masked, clipped: UInt32
    }

    func draw(ink input: any MTLTexture, alpha coverage: any MTLTexture, source: IntPoint, destination: IntPoint,
              size: IntSize, opacity: Float, first: Bool = false, associated: Bool, clipped: Bool = false,
              mask: (any MTLTexture)?, maskOrigin: IntPoint, outside: Float, command: FrameCommand,
              inkLease: Metal4Residency.Lease? = nil, alphaLease: Metal4Residency.Lease? = nil) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        func vector(_ p: IntPoint) -> SIMD2<Int32> { SIMD2(Int32(clamping: p.x), Int32(clamping: p.y)) }
        var params = Parameters(src: vector(source), dst: vector(destination), maskOrigin: vector(maskOrigin),
                                opacity: opacity, outside: outside, first: first ? 1 : 0, associated: associated ? 1 : 0,
                                masked: mask == nil ? 0 : 1, clipped: clipped ? 1 : 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(input, index: 0, residency: inkLease)
        encoder.setTexture(coverage, index: 1, residency: alphaLease)
        encoder.setTexture(ink, index: 2)
        encoder.setTexture(alpha, index: 3)
        encoder.setTexture(mask ?? coverage, index: 4)
        try encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        dispatch(encoder, pipeline: pipeline, size: size)
        encoder.textureBarrier()
    }
}
