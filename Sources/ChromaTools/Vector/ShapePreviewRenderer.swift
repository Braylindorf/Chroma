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

    private let worker = PreviewWorker<(shape: ShapeContent, raster: RasterContent, bounds: IntRect?)?>("Chroma shape preview")

    func isLive(_ generation: UInt64) -> Bool { worker.isLive(generation) }
    func cancel() { worker.cancel() }
    @MainActor var hasPendingResult: Bool { worker.hasPendingResult }
    @MainActor func finishLatest() { worker.finishLatest() }

    /// Queues `shape` for rendering. `deliver` runs on the main actor with the result, unless `cancel()` came first.
    func submit(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat,
                deliver: @escaping @MainActor @Sendable (Result) -> Void) {
        submit({ shape }, colorSpace: colorSpace, format: format, deliver: deliver)
    }

    /// The same for a shape worked out on the worker. Nil shows nothing. 16-bit pixels share the tiles of `baseline` that
    /// come out the same.
    func submit(_ make: @escaping @Sendable () -> ShapeContent?, colorSpace: CGColorSpace, format: PixelFormat,
                retaining baseline: RasterContent? = nil, deliver: @escaping @MainActor @Sendable (Result) -> Void) {
        worker.submit({
            guard let shape = make() else { return nil }
            let raster = ShapeRenderer.render(shape, colorSpace: colorSpace, format: format, retaining: baseline)
            return (shape, raster, raster.contentBounds())
        }, deliver: { output, generation in
            guard let output else { return }
            deliver(Result(generation: generation, shape: output.shape, raster: output.raster, bounds: output.bounds))
        })
    }
}
