import ChromaCore
import CoreGraphics
import Metal
import PrismColorCore
import Synchronization

/// Shared between panel workers and canvas preparation on this device. Commands retain bound resources.
final class ProfileDisplayCache: Sendable {
    private let last = Mutex<(String, ProfilePresentation)?>(nil)

    func resolve(_ profile: WorkingColorProfile, context: MetalContext) throws -> ProfilePresentation {
        try last.withLock { entry in
            if entry?.0 == profile.digest, let presentation = entry?.1 { return presentation }
            let presentation = try ProfilePresentation(profile, context: context)
            entry = (profile.digest, presentation)
            return presentation
        }
    }
}

final class ProfilePresentation: @unchecked Sendable {
    let kernel: ProfileDisplayKernel?
    private let display: ProfileDisplayConversion
    private enum Pipeline {
        case ready(any MTLRenderPipelineState)
        case unsupported
    }
    private let pipelines = Mutex<[MTLPixelFormat: Pipeline]>([:])

    init(_ profile: WorkingColorProfile, context: MetalContext) throws {
        display = try profile.displayConversion()
        kernel = ProfileDisplayKernel(transform: display.transform, device: context.device)
    }

    /// Evaluate the same generated stages in the canvas fragment, after filtering either image source.
    func canvasPipeline(_ format: MTLPixelFormat, context: MetalContext) -> (any MTLRenderPipelineState)? {
        guard let kernel else { return nil }
        return pipelines.withLock { states in
            if states[format] == nil {
                let source = [kernel.source, ShaderSources.common, ShaderSources.canvasRegion(managed: true)]
                    .joined(separator: "\n")
                let descriptor = MTLRenderPipelineDescriptor()
                if let library = try? context.device.makeLibrary(source: source, options: nil),
                   let vertex = context.library.makeFunction(name: "chroma_quad_vertex"),
                   let fragment = library.makeFunction(name: "chroma_canvas_region_fragment") {
                    descriptor.vertexFunction = vertex
                    descriptor.fragmentFunction = fragment
                    descriptor.colorAttachments[0].pixelFormat = format
                    if let pipeline = try? context.device.makeRenderPipelineState(descriptor: descriptor) {
                        states[format] = .ready(pipeline)
                        return pipeline
                    }
                }
                states[format] = .unsupported
            }
            if case .ready(let pipeline) = states[format] { return pipeline }
            return nil
        }
    }

    /// Panels and the canvas fallback consume the same associated composite. The alpha view
    /// supplies the engine's separate red coverage lane without copying or extracting a plane.
    func converted(_ texture: any MTLTexture, context: MetalContext) throws -> any MTLTexture {
        let size = IntSize(width: texture.width, height: texture.height)
        let output = try context.makeCompositeTexture(size, storage: .shared)
        let command = try context.makeFrameCommand(label: "Chroma profile presentation")
        if let kernel, let coverage = texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D,
                levels: 0..<1, slices: 0..<1, swizzle: .init(red: .alpha, green: .alpha, blue: .alpha, alpha: .alpha)) {
            try kernel.encode(ink: texture, alpha: coverage, into: output, command: command)
            try command.complete()
        } else {
            let staging = try context.makeCompositeTexture(size, storage: .shared, format: texture.pixelFormat)
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.copy(from: texture, origin: MTLOrigin(), size: MTLSize(width: size.width, height: size.height, depth: 1),
                      to: staging, origin: MTLOrigin())
            blit.endEncoding()
            try command.complete()
            try convertRows(staging, into: output)
        }
        return output
    }

    /// Only completed floating-point composites enter this fallback. Keep Float32 until output rounding.
    func convertRows(_ input: any MTLTexture, into output: any MTLTexture) throws {
        let reference = display.linear
        let conversion = display.transform
        let width = input.width
        var row = [SIMD4<Float>](repeating: .zero, count: width)
        var half = [SIMD4<Float16>](repeating: .zero, count: width)
        for y in 0..<input.height {
            try Task.checkCancellation()
            let region = MTLRegionMake2D(0, y, width, 1)
            if input.pixelFormat == .rgba32Float {
                input.getBytes(&row, bytesPerRow: width * 16, from: region, mipmapLevel: 0)
            } else {
                input.getBytes(&half, bytesPerRow: width * 8, from: region, mipmapLevel: 0)
                for x in row.indices { row[x] = SIMD4<Float>(half[x]) }
            }
            for x in row.indices where row[x].w > 0 {
                let alpha = row[x].w
                row[x] /= alpha
                row[x].w = alpha
            }
            if let reference {
                for x in row.indices {
                    let a = Double(row[x].w)
                    let rgb = try reference.linearRGB(SIMD4<Double>(row[x]))
                    half[x] = a > 0 ? SIMD4<Float16>(SIMD4(rgb * a, a)) : .zero
                }
            } else {
                let n = conversion.sourceChannels
                let encoded = try conversion.convert(row.flatMap { v in (0..<n).map { v[$0] } })
                for x in row.indices {
                    let a = row[x].w
                    func component(_ c: Int) -> Float {
                        let v = encoded[3*x+c], u = abs(v)
                        return copysign(u <= 0.04045 ? u / 12.92 : pow((u+0.055)/1.055, 2.4), v) * a
                    }
                    half[x] = SIMD4<Float16>(SIMD4(component(0), component(1), component(2), a))
                }
            }
            output.replace(region: region, mipmapLevel: 0, withBytes: &half, bytesPerRow: width * 8)
        }
    }
}

extension MetalContext {
    /// Presents a small, associated layer thumbnail in the document's display encoding.
    package func thumbnailImage(_ pixels: PixelBuffer, profile: WorkingColorProfile) throws -> CGImage? {
        if profile.usesTaggedPresentation { return pixels.makeCGImage(colorSpace: profile.cgColorSpace) }
        let display = try profileDisplays.resolve(profile, context: self)
        let texture = try display.converted(makeTexture(pixels), context: self)
        return readback(texture).makeCGImage(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
    }
}
