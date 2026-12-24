import ChromaCore
import Foundation
import Metal
import Synchronization

/// The consumer holds one readback slot while the producer fills the other. Only the
/// producer accesses the compositor and its scratch texture. It submits one Metal chunk at a time.
final class MetalCompositeBands: CompositeBandSource {
    let size: IntSize
    private let renderer: Renderer
    private let deep: Bool
    private let producer = DispatchQueue(label: "Chroma export composite", qos: .userInitiated)
    private var current: Readback?
    private var next: Readback?
    private var buffers: [BandStorage] = []

    init(_ document: Document, context: MetalContext, region: IntRect? = nil, exactOutput: Bool = false,
         only layers: Set<LayerID>? = nil, effectDomain: IntRect? = nil) throws {
        let region = region ?? document.bounds
        size = region.size
        deep = try LayerTreeStack.needsWorker(document)
        renderer = try LayerTreeStack.run(ifNeeded: deep) {
            try Renderer(document, context: context, region: region, exactOutput: exactOutput, only: layers, effectDomain: effectDomain)
        }
        let readbackDevice: (any MTLDevice)? = renderer.format == .rgba32f ? context.device : nil
        for _ in 0..<2 {
            buffers.append(try BandStorage(byteCount: renderer.bytesPerRow * renderer.bandHeight,
                                           size: size, device: readbackDevice))
        }
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        precondition((0..<size.height).contains(row))
        if current?.rows.contains(row) != true {
            if let next, next.rows.contains(row) {
                recycle(current)
                current = next
                self.next = nil
            } else {
                recycle(current)
                recycle(next)
                next = nil
                current = schedule(startingAt: row / renderer.bandHeight * renderer.bandHeight)
            }
        }
        guard let current else { return }
        if next == nil, current.rows.upperBound < size.height {
            next = schedule(startingAt: current.rows.upperBound)
        }
        try current.wait()
        let bytes = UnsafeRawBufferPointer(start: current.buffer.address,
                                          count: current.rows.count * renderer.bytesPerRow)
        var band = CompositeBand(rows: current.rows, bytesPerRow: renderer.bytesPerRow, pixels: bytes)
        band.format = renderer.format
        try consume(band)
    }

    private func recycle(_ readback: Readback?) {
        guard let readback else { return }
        _ = try? readback.wait()
        buffers.append(readback.buffer)
    }

    private func schedule(startingAt y: Int) -> Readback {
        let readback = Readback(rows: y..<min(y + renderer.bandHeight, size.height), buffer: buffers.removeLast())
        producer.async { [renderer, deep] in
            do {
                try LayerTreeStack.run(ifNeeded: deep) { renderer.submit(readback) }
            } catch { readback.finish(.failure(error)) }
        }
        return readback
    }

    // The producer and consumer transfer ownership at waits on Readback. Each slot is
    // writable only by the producer until completion, then read-only for the consumer.
    private final class BandStorage: @unchecked Sendable {
        let address: UnsafeMutableRawPointer
        let buffer: (any MTLBuffer)?

        init(byteCount: Int, size: IntSize, device: (any MTLDevice)?) throws {
            if let device {
                guard let buffer = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
                    throw RenderError.textureAllocation(size)
                }
                self.buffer = buffer
                address = buffer.contents()
                return
            }
            var pointer: UnsafeMutableRawPointer?
            guard posix_memalign(&pointer, Int(getpagesize()), byteCount) == 0, let pointer else {
                throw RenderError.textureAllocation(size)
            }
            buffer = nil
            address = pointer
        }

        deinit { if buffer == nil { free(address) } }
    }

    // The semaphore publishes the result. Only the serial consumer waits on a ticket.
    private final class Readback: @unchecked Sendable {
        let rows: Range<Int>
        let buffer: BandStorage
        private let done = DispatchSemaphore(value: 0)
        private let result = Mutex<Result<Void, any Error>?>(nil)

        init(rows: Range<Int>, buffer: BandStorage) {
            self.rows = rows
            self.buffer = buffer
        }

        func finish(_ value: Result<Void, any Error>) {
            result.withLock { $0 = value }
            done.signal()
        }

        func wait() throws {
            if let value = result.withLock({ $0 }) { return try value.get() }
            done.wait()
            try result.withLock { try $0?.get() }
        }
    }

    // Initialized before submission and then confined to the producer queue.
    private final class Renderer: @unchecked Sendable {
        // Preserve the legacy readback's approximate chunk area in a shorter, wider band.
        private static let chunkWidth = 2048
        let bytesPerRow: Int
        let format: PixelFormat
        let bandHeight: Int
        private let compositor: Compositor
        private let styles = LayerStyleCache(budget: 24 * 1024 * 1024)
        private let bounds: IntRect
        private let mode: ColorMode
        private let plan: [RenderLayer]
        private let scratch: any MTLTexture
        private let exactOutput: Bool
        private let float32Readback: Bool

        init(_ document: Document, context: MetalContext, region: IntRect, exactOutput: Bool,
             only layers: Set<LayerID>?, effectDomain: IntRect?) throws {
            let size = region.size
            guard !size.isEmpty, size.width <= 300_000, size.height <= 300_000 else {
                throw RenderError.textureAllocation(size)
            }
            bounds = region
            self.exactOutput = exactOutput
            float32Readback = document.pixelFormat == .rgba32f
            mode = document.colorMode
            plan = RenderLayer.plan(document, only: layers)
            compositor = Compositor(context: context)
            _ = styles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false, effectDomain: effectDomain)
            // Aligned staging rows let each chunk copy directly to its horizontal offset.
            format = exactOutput || float32Readback ? .rgba32f : .rgba16f
            bytesPerRow = (size.width * format.bytesPerPixel + 255) / 256 * 256
            bandHeight = min(size.height, 512, max(1, 24 * 1024 * 1024 / bytesPerRow))
            scratch = try context.makeCompositeTexture(
                IntSize(width: min(size.width, Self.chunkWidth), height: bandHeight),
                storage: format == .rgba32f ? .private : .shared, format: format.metalFormat)
        }

        func submit(_ readback: Readback) {
            do {
                let region = IntRect(x: bounds.x, y: bounds.y + readback.rows.lowerBound,
                                     width: bounds.width, height: readback.rows.count)
                try region.forEachChunk(width: Self.chunkWidth, height: bandHeight) { rect in
                    try autoreleasepool {
                        try render(rect, into: readback.buffer)
                        styles.trim()
                    }
                }
                readback.finish(.success(()))
            } catch {
                readback.finish(.failure(error))
            }
        }

        private func render(_ rect: IntRect, into output: BandStorage) throws {
            // Reuse the device's command queue and use a separate compositor snapshot.
            // One chunk in flight allows canvas frames to enqueue between export chunks.
            let command = try compositor.makeCompositeCommand()
            command.label = "Chroma export chunk"
            try compositor.encode(plan, styles: styles,
                                  into: CompositePlane(texture: scratch, origin: rect.origin),
                                  region: rect, command: command, outputMode: mode, exactOutput: exactOutput,
                                  float32Readback: float32Readback)
            let offset = (rect.x - bounds.x) * format.bytesPerPixel
            if let buffer = output.buffer {
                guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
                blit.copy(from: scratch, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                          sourceSize: MTLSize(width: rect.width, height: rect.height, depth: 1),
                          to: buffer, destinationOffset: offset, destinationBytesPerRow: bytesPerRow,
                          destinationBytesPerImage: 0)
                blit.endEncoding()
            }

            // Retire each chunk's temporary textures before encoding the next. While this
            // producer waits for Metal, the file encoder can consume the other readback slot.
            let done = DispatchSemaphore(value: 0)
            command.addCompletedHandler { _ in done.signal() }
            command.commit()
            done.wait()
            guard command.status == .completed else {
                throw RenderError.commandFailure(command.error?.localizedDescription)
            }
            if output.buffer == nil {
                scratch.getBytes(output.address + offset, bytesPerRow: bytesPerRow,
                                 from: MTLRegionMake2D(0, 0, rect.width, rect.height), mipmapLevel: 0)
            }
        }
    }
}

final class SmallExportComposite: CompositeBandSource {
    private let pixels: PixelBuffer
    var size: IntSize { pixels.size }
    var materializedPixels: PixelBuffer? { pixels }

    init(_ pixels: PixelBuffer) { self.pixels = pixels }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        precondition((0..<size.height).contains(row))
        try pixels.data.withUnsafeBytes {
            try consume(CompositeBand(rows: 0..<size.height, bytesPerRow: pixels.bytesPerRow, pixels: $0))
        }
    }
}
