// Off-main-thread rasterization for live shape drags.
import ChromaCore
import CoreGraphics

/// Rasterizes shape previews on a `PreviewWorker` so a drag never rasterizes on the main thread.
final class ShapePreviewRenderer: Sendable {
    struct Result: Sendable {
        let generation: UInt64
        let shape: ShapeContent
        let raster: RasterContent
        let bounds: IntRect?
    }

    private let worker = PreviewWorker<(raster: RasterContent, bounds: IntRect?)>("Chroma shape preview")

    func isLive(_ generation: UInt64) -> Bool { worker.isLive(generation) }
    func cancel() { worker.cancel() }

    /// Queues `shape` for rendering. `deliver` runs on the main actor with the result, unless `cancel()` came first.
    func submit(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat,
                deliver: @escaping @MainActor @Sendable (Result) -> Void) {
        worker.submit({
            let raster = ShapeRenderer.render(shape, colorSpace: colorSpace, format: format)
            return (raster, raster.contentBounds())
        }, deliver: { output, generation in
            deliver(Result(generation: generation, shape: shape, raster: output.raster, bounds: output.bounds))
        })
    }
}
