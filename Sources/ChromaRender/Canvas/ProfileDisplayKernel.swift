import ChromaCore
import Metal
import PrismColorApple
import PrismColorCore
import PrismColorMetal

/// Compiles a profile-specific kernel for Chroma's existing accelerated display path.
final class ProfileDisplayKernel {
    let resources: MetalResources

    convenience init?(profile: CMYKProfile, device: any MTLDevice) throws {
        try self.init(transform: Self.preview(profile), device: device)
    }

    let source: String

    init?(transform: InkColorTransform, device: any MTLDevice) {
        guard case .owned = transform.route,
              case .recognized(let plan) = transform.conversion.inspectPlan(linearDisplayP3: true),
              let program = try? MetalProgram(plan),
              let kernel = try? MetalResources(program, device: device) else { return nil }
        self.source = program.source
        resources = kernel
    }

    static func preview(_ profile: CMYKProfile) throws -> InkColorTransform {
        try preview(profile.appleProfile)
    }

    static func preview(_ source: AppleProfile) throws -> InkColorTransform {
        try ProfileDisplayConversion.transform(from: source)
    }

    /// Interpret associated document channels with a separate coverage texture and write linear P3.
    func encode(ink: any MTLTexture, alpha: any MTLTexture, into output: any MTLTexture, command: FrameCommand) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        let pipeline = resources.display
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(ink, index: 0)
        encoder.setTexture(alpha, index: 1)
        // Bind through FrameComputeEncoder so Metal 4 retains both PrismColor table resources.
        encoder.setTexture(resources.table, index: 2)
        encoder.setTexture(output, index: 3)
        encoder.setBuffer(resources.coefficients, offset: 0, index: 0)
        dispatch(encoder, pipeline: pipeline, size: IntSize(width: output.width, height: output.height))
        encoder.endEncoding()
    }
}
