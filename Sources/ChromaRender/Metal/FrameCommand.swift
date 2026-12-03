import ChromaCore
import Foundation
import Metal

/// One submission's completion and timing, independent of the encoding API.
struct FrameCompletion: Sendable {
    let error: String?
    let gpuSeconds: Double?
    var residencyTiming: ResidencyTiming?

    init(error: (any Error)?, start: Double, end: Double) {
        self.error = error?.localizedDescription
        gpuSeconds = error == nil && start > 0 && end >= start ? end - start : nil
    }
}

/// Canvas commands share their encoding with the legacy compositor without changing
/// the public queue used by export, tools and CPU readback.
enum FrameCommand {
    case legacy(any MTLCommandBuffer)
    case metal4(Metal4Frame)

    var usesMetal4: Bool {
        if case .metal4 = self { return true }
        return false
    }

    var label: String? {
        get {
            switch self {
            case .legacy(let command): command.label
            case .metal4(let frame): frame.slot.command.label
            }
        }
        nonmutating set {
            switch self {
            case .legacy(let command): command.label = newValue
            case .metal4(let frame): frame.slot.command.label = newValue
            }
        }
    }

    var failed: Bool {
        switch self {
        case .legacy(let command): command.status == .error
        case .metal4(let frame): frame.completion.result?.error != nil
        }
    }

    var finished: Bool {
        switch self {
        case .legacy(let command): command.status.rawValue >= MTLCommandBufferStatus.completed.rawValue
        case .metal4(let frame): frame.completion.result != nil
        }
    }

    var gpuSeconds: Double? {
        switch self {
        case .legacy(let command):
            guard command.status == .completed else { return nil }
            return FrameCompletion(error: nil, start: command.gpuStartTime, end: command.gpuEndTime).gpuSeconds
        case .metal4(let frame):
            return frame.completion.result?.gpuSeconds
        }
    }

    func makeComputeCommandEncoder() -> FrameComputeEncoder? {
        switch self {
        case .legacy(let command):
            return command.makeComputeCommandEncoder().map(FrameComputeEncoder.legacy)
        case .metal4(let frame):
            return frame.makeComputeEncoder().map { .metal4($0, frame) }
        }
    }

    func makeBlitCommandEncoder() -> FrameBlitEncoder? {
        switch self {
        case .legacy(let command):
            return command.makeBlitCommandEncoder().map(FrameBlitEncoder.legacy)
        case .metal4(let frame):
            return frame.makeComputeEncoder().map { .metal4($0, frame) }
        }
    }

    func makeRenderCommandEncoder(descriptor: MTLRenderPassDescriptor) -> FrameRenderEncoder? {
        switch self {
        case .legacy(let command):
            return command.makeRenderCommandEncoder(descriptor: descriptor).map(FrameRenderEncoder.legacy)
        case .metal4(let frame):
            return frame.makeRenderEncoder(descriptor).map { .metal4($0, frame) }
        }
    }

    func present(_ drawable: any MTLDrawable, residency: @autoclosure () -> (any MTLResidencySet)?) {
        switch self {
        case .legacy(let command): command.present(drawable)
        case .metal4(let frame): frame.present(drawable, residency: residency())
        }
    }

    func commit(_ completed: (@Sendable (FrameCompletion) -> Void)? = nil) {
        switch self {
        case .legacy(let command):
            if let completed {
                command.addCompletedHandler {
                    completed(FrameCompletion(error: $0.error, start: $0.gpuStartTime, end: $0.gpuEndTime))
                }
            }
            command.commit()
        case .metal4(let frame):
            frame.commit(completed)
        }
    }

    /// For synchronous readback and offscreen benchmarks.
    func complete(onSubmit: (() -> Void)? = nil) throws {
        commit()
        onSubmit?()
        try waitUntilCompleted()
    }

    func waitUntilCompleted() throws {
        switch self {
        case .legacy(let command):
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.commandFailure(command.error?.localizedDescription) }
        case .metal4(let frame):
            let result = frame.waitForCompletion()
            if let error = result.error { throw RenderError.commandFailure(error) }
        }
    }

    func registerDisplayResource(_ resource: any MTLResource) -> Metal4Residency.Lease? {
        if case .metal4(let frame) = self { return frame.registerResource(resource) }
        return nil
    }

    func measureResidency() {
        if case .metal4(let frame) = self { frame.measuresResidency = true }
    }

    var residencyTiming: ResidencyTiming? {
        if case .metal4(let frame) = self { return frame.completion.result?.residencyTiming }
        return nil
    }

    var residentBytes: UInt64 {
        if case .metal4(let frame) = self { return frame.residentBytes }
        return 0
    }
}

enum FrameComputeEncoder {
    case legacy(any MTLComputeCommandEncoder)
    case metal4(any MTL4ComputeCommandEncoder, Metal4Frame)

    var label: String? {
        get {
            switch self {
            case .legacy(let encoder): encoder.label
            case .metal4(let encoder, _): encoder.label
            }
        }
        nonmutating set {
            switch self {
            case .legacy(let encoder): encoder.label = newValue
            case .metal4: break
            }
        }
    }

    func setComputePipelineState(_ pipeline: any MTLComputePipelineState) {
        switch self {
        case .legacy(let encoder): encoder.setComputePipelineState(pipeline)
        case .metal4(let encoder, _): encoder.setComputePipelineState(pipeline)
        }
    }

    func setTexture(_ texture: any MTLTexture, index: Int, residency: Metal4Residency.Lease? = nil) {
        switch self {
        case .legacy(let encoder): encoder.setTexture(texture, index: index)
        case .metal4(_, let frame): frame.slot.setTexture(texture, index: index, residency: residency)
        }
    }

    func setBuffer(_ buffer: any MTLBuffer, offset: Int, index: Int) {
        switch self {
        case .legacy(let encoder): encoder.setBuffer(buffer, offset: offset, index: index)
        case .metal4(_, let frame):
            frame.slot.setBuffer(buffer, offset: offset, index: index)
        }
    }

    func setBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) throws {
        switch self {
        case .legacy(let encoder): encoder.setBytes(bytes, length: length, index: index)
        case .metal4(_, let frame): try frame.slot.setBytes(bytes, length: length, index: index)
        }
    }

    func dispatchThreads(_ grid: MTLSize, threadsPerThreadgroup: MTLSize) {
        switch self {
        case .legacy(let encoder): encoder.dispatchThreads(grid, threadsPerThreadgroup: threadsPerThreadgroup)
        case .metal4(let encoder, let frame):
            frame.prepareComputeWork(.dispatch, encoder: encoder)
            encoder.dispatchThreads(threadsPerGrid: grid, threadsPerThreadgroup: threadsPerThreadgroup)
        }
    }

    func dispatchThreadgroups(_ grid: MTLSize, threadsPerThreadgroup: MTLSize) {
        switch self {
        case .legacy(let encoder): encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: threadsPerThreadgroup)
        case .metal4(let encoder, let frame):
            frame.prepareComputeWork(.dispatch, encoder: encoder)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: grid, threadsPerThreadgroup: threadsPerThreadgroup)
        }
    }

    func textureBarrier() {
        switch self {
        case .legacy(let encoder): encoder.memoryBarrier(scope: .textures)
        case .metal4(_, let frame): frame.requireComputeBarrier()
        }
    }

    func endEncoding() {
        switch self {
        case .legacy(let encoder): encoder.endEncoding()
        case .metal4: break
        }
    }
}

func dispatch(_ encoder: FrameComputeEncoder, pipeline: any MTLComputePipelineState, size: IntSize) {
    let width = pipeline.threadExecutionWidth
    let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)
    encoder.dispatchThreads(MTLSize(width: size.width, height: size.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
}

enum FrameBlitEncoder {
    case legacy(any MTLBlitCommandEncoder)
    case metal4(any MTL4ComputeCommandEncoder, Metal4Frame)

    func copy(from source: any MTLTexture, origin: MTLOrigin, size: MTLSize,
              to destination: any MTLTexture, origin destinationOrigin: MTLOrigin) {
        switch self {
        case .legacy(let encoder):
            encoder.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                         to: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: destinationOrigin)
        case .metal4(let encoder, let frame):
            frame.slot.retain(source)
            frame.slot.retain(destination)
            frame.prepareComputeWork(.blit, encoder: encoder)
            encoder.copy(sourceTexture: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                         destinationTexture: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: destinationOrigin)
        }
    }

    func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) {
        switch self {
        case .legacy(let encoder): encoder.fill(buffer: buffer, range: range, value: value)
        case .metal4(let encoder, let frame):
            frame.slot.retain(buffer)
            frame.prepareComputeWork(.blit, encoder: encoder)
            encoder.fill(buffer: buffer, range: range, value: value)
        }
    }

    func generateMipmaps(for texture: any MTLTexture) {
        switch self {
        case .legacy(let encoder): encoder.generateMipmaps(for: texture)
        case .metal4(let encoder, let frame):
            frame.slot.retain(texture)
            frame.prepareComputeWork(.blit, encoder: encoder)
            encoder.generateMipmaps(texture: texture)
        }
    }

    func endEncoding() {
        switch self {
        case .legacy(let encoder): encoder.endEncoding()
        case .metal4: break
        }
    }
}

enum FrameRenderEncoder {
    case legacy(any MTLRenderCommandEncoder)
    case metal4(any MTL4RenderCommandEncoder, Metal4Frame)

    func drawQuad(pipeline: any MTLRenderPipelineState, uniforms: inout CanvasUniformsCPU,
                  texture: any MTLTexture, overview: (any MTLTexture)? = nil,
                  display: ProfileDisplayKernel? = nil) throws {
        let length = MemoryLayout<CanvasUniformsCPU>.stride
        switch self {
        case .legacy(let encoder):
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&uniforms, length: length, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            if let display {
                encoder.setFragmentTexture(display.resources.table, index: 2)
                encoder.setFragmentBuffer(display.resources.coefficients, offset: 0, index: 1)
            }
            if let overview { encoder.setFragmentTexture(overview, index: 1) }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        case .metal4(let encoder, let frame):
            encoder.setRenderPipelineState(pipeline)
            try frame.slot.setBytes(&uniforms, length: length, index: 0)
            frame.slot.setTexture(texture, index: 0, residency: nil)
            if let display {
                frame.slot.setTexture(display.resources.table, index: 2, residency: nil)
                frame.slot.setBuffer(display.resources.coefficients, offset: 0, index: 1)
            }
            if let overview { frame.slot.setTexture(overview, index: 1, residency: nil) }
            encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1,
                                   baseInstance: 0)
        }
    }

    func drawTransformHandles(_ vertices: [CanvasTransformVertex], pipeline: any MTLRenderPipelineState) throws {
        try vertices.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress else { return }
            switch self {
            case .legacy(let encoder):
                encoder.setRenderPipelineState(pipeline)
                let stride = MemoryLayout<CanvasTransformVertex>.stride
                let batchSize = 96
                for start in Swift.stride(from: 0, to: vertices.count, by: batchSize) {
                    let count = min(batchSize, vertices.count - start)
                    encoder.setVertexBytes(bytes.advanced(by: start * stride), length: count * stride, index: 1)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
                }
            case .metal4(let encoder, let frame):
                encoder.setRenderPipelineState(pipeline)
                try frame.slot.setBytes(bytes, length: raw.count, index: 1)
                encoder.setArgumentTable(frame.slot.arguments, stages: .vertex)
                encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: vertices.count,
                                       instanceCount: 1, baseInstance: 0)
            }
        }
    }

    func endEncoding() {
        switch self {
        case .legacy(let encoder): encoder.endEncoding()
        case .metal4(let encoder, _): encoder.endEncoding()
        }
    }
}
