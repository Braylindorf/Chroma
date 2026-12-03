// Off-main-thread rasterization for live shape drags.
import ChromaCore
import CoreGraphics
import Dispatch
import Foundation

/// Rasterizes shape previews on a background queue so a drag never rasterizes on the main thread.
///
/// While a render is in flight, keep only the newest waiting request and discard superseded results.
final class ShapePreviewRenderer: @unchecked Sendable {
    struct Result: Sendable {
        let generation: UInt64
        let shape: ShapeContent
        let raster: RasterContent
        let bounds: IntRect?
    }

    private struct Request {
        let generation: UInt64
        let shape: ShapeContent
        let colorSpace: CGColorSpace
        let format: PixelFormat
        let deliver: @MainActor @Sendable (Result) -> Void
    }

    private let queue = DispatchQueue(label: "Chroma shape preview", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: Request?
    private var draining = false
    private var latest: UInt64 = 0

    /// The generation of the newest request (or cancellation); results from older ones are stale.
    var currentGeneration: UInt64 { lock.withLock { latest } }

    /// Queues `shape` for rendering, replacing any request that hasn't started. `deliver` runs on the
    /// main actor with the result, unless a newer request or `cancel()` superseded it.
    func submit(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat,
                deliver: @escaping @MainActor @Sendable (Result) -> Void) {
        let start: Bool = lock.withLock {
            latest &+= 1
            pending = Request(generation: latest, shape: shape, colorSpace: colorSpace, format: format, deliver: deliver)
            let idle = !draining
            draining = true
            return idle
        }
        guard start else { return }
        queue.async { [self] in drain() }
    }

    /// Drops queued work; any render in flight is discarded when it finishes.
    func cancel() {
        lock.withLock {
            latest &+= 1
            pending = nil
        }
    }

    private func drain() {
        while let request: Request = lock.withLock({
            let next = pending
            pending = nil
            if next == nil { draining = false }
            return next
        }) {
            let raster = ShapeRenderer.render(request.shape, colorSpace: request.colorSpace, format: request.format)
            let result = Result(generation: request.generation, shape: request.shape, raster: raster,
                                bounds: raster.contentBounds())
            guard result.generation == currentGeneration else { continue }
            let deliver = request.deliver
            DispatchQueue.main.async { MainActor.assumeIsolated { deliver(result) } }
        }
    }
}
