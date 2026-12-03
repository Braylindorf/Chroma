// Off-main-thread rasterization for live shape drags.
import ChromaCore
import CoreGraphics
import Dispatch
import Foundation

/// Rasterizes shape previews on a background queue so a drag never rasterizes on the main thread.
///
/// While a render is in flight, keep only the newest waiting request. Superseded results are discarded unless their
/// request asked for them.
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
        let deliversSuperseded: Bool
        let deliver: @MainActor @Sendable (Result) -> Void
    }

    private let queue = DispatchQueue(label: "Chroma shape preview", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: Request?
    private var draining = false
    private var latest: UInt64 = 0
    private var cancelled: UInt64 = 0

    /// The generation of the newest request (or cancellation); results from older ones are stale.
    var currentGeneration: UInt64 { lock.withLock { latest } }

    /// Whether nothing has been cancelled since this request. Results arrive in the order they were requested.
    func isLive(_ generation: UInt64) -> Bool { lock.withLock { generation > cancelled } }

    /// Queues `shape` for rendering, replacing any request that hasn't started. `deliver` runs on the
    /// main actor with the result, unless a newer request or `cancel()` superseded it. With `deliversSuperseded` only
    /// `cancel()` stops it, so a drag whose events outrun the renderer still shows pixels.
    func submit(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat, deliversSuperseded: Bool = false,
                deliver: @escaping @MainActor @Sendable (Result) -> Void) {
        let start: Bool = lock.withLock {
            latest &+= 1
            pending = Request(generation: latest, shape: shape, colorSpace: colorSpace, format: format,
                              deliversSuperseded: deliversSuperseded, deliver: deliver)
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
            cancelled = latest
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
            guard request.deliversSuperseded ? isLive(result.generation) : result.generation == currentGeneration else { continue }
            let deliver = request.deliver
            DispatchQueue.main.async { MainActor.assumeIsolated { deliver(result) } }
        }
    }
}
