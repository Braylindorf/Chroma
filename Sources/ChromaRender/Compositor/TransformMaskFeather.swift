import ChromaCore
import Metal

/// Filters a linked mask in its destination coordinates, using the settled mask's box kernels.
struct TransformMaskFeather {
    let grid: DisplayGrid
    let input: IntRect
    private let widths: [Int]
    private let destination: IntRect
    private let display: DisplayGrid
    private let settings: MaskAdjustments

    init(_ settings: MaskAdjustments, destination: IntRect, maskBounds: IntRect, display: DisplayGrid) {
        self.settings = settings
        self.destination = destination
        self.display = display
        // Use the whole mask's display extent so adjacent chunks choose the same grid.
        // A wide feather on a large, minified mask can use one cell per display pixel:
        // the blur still spans at least eight cells at that level.
        let displayBounds = display.covering(maskBounds)
        let fitsBudget = Double(displayBounds.width) * Double(displayBounds.height) <= 131_072
        let wideAtDisplayScale = settings.feather >= 8 * Double(display.factor)
        let tapsAcross = fitsBudget ? 4 : (wideAtDisplayScale ? 1 : 2)
        grid = DisplayGrid(factor: max(settings.step, display.factor / tapsAcross, 1))
        widths = grid.factor == settings.step ? settings.boxWidths
            : FeatherBlur.widths(radius: settings.feather / Double(grid.factor))
        let halo = widths.reduce(0) { $0 + $1 / 2 }
        let support = halo + (grid.factor > 1 ? 1 : 0)
        input = grid.covering(display.documentRect(destination)).insetBy(dx: -support, dy: -support)
    }

    func encode(_ source: CompositePlane, format: MTLPixelFormat, context: MetalContext,
                command: FrameCommand) throws -> CompositePlane {
        func plane(_ rect: IntRect, format: MTLPixelFormat) throws -> CompositePlane {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: rect.width, height: rect.height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let texture = context.makeDisplayTexture(descriptor, usage: .scratch) else {
                throw RenderError.textureAllocation(rect.size)
            }
            return CompositePlane(texture: texture, origin: rect.origin, residency: context.registerDisplayResource(texture))
        }

        let box = widths.isEmpty ? nil : try context.computePipeline("chroma_transform_mask_box")
        let resolve = try context.computePipeline("chroma_transform_mask_resolve")
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        encoder.label = "Chroma transform mask feather"

        func run(_ pipeline: any MTLComputePipelineState, from source: CompositePlane, to target: CompositePlane) {
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source.texture, index: 0, residency: source.residency)
            encoder.setTexture(target.texture, index: 1, residency: target.residency)
        }

        var rect = input
        var blurred = source
        if let box {
            for width in widths {
                for direction in [SIMD2<Int32>(1, 0), SIMD2<Int32>(0, 1)] {
                    let radius = width / 2
                    rect = rect.insetBy(dx: Int(direction.x) * radius, dy: Int(direction.y) * radius)
                    let target = try plane(rect, format: .r16Float)
                    var args = SIMD4(direction.x, direction.y, Int32(width), 0)
                    run(box, from: blurred, to: target)
                    try encoder.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
                    dispatch(encoder, pipeline: box, size: rect.size)
                    encoder.textureBarrier()
                    blurred = target
                }
            }
        }

        let output = try plane(destination, format: format)
        let offset = display.documentRect(destination).origin - grid.documentRect(rect).origin
        let ratio = Float(display.factor) / Float(grid.factor)
        var geometry = SIMD4(Float(offset.x) / Float(grid.factor), Float(offset.y) / Float(grid.factor),
                             ratio, Float(settings.density))
        // Split at cell centers to integrate the bilinear reconstruction. A finer display
        // pixel sits entirely within one segment, and one sample suffices there.
        var subdivisions = UInt32(ratio < 1 ? 1 : Int(ratio) * (grid.factor > 1 ? 2 : 1))
        run(resolve, from: blurred, to: output)
        try encoder.setBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 0)
        try encoder.setBytes(&subdivisions, length: MemoryLayout.size(ofValue: subdivisions), index: 1)
        dispatch(encoder, pipeline: resolve, size: destination.size)
        return output
    }
}
