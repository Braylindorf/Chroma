import ChromaCore
import Foundation
import Metal
import Synchronization

struct DisplayPreviewSource: @unchecked Sendable {
    let texture: any MTLTexture
    let target: CanvasTarget
    var residency: Metal4Residency.Lease? = nil
}

/// A shared, low-resolution display level for progressive frames and panel readback.
/// It publishes immutable textures on the same command queue used by their consumers.
final class DisplayOverview: @unchecked Sendable {
    private let lock = NSLock()
    private let viewport = ViewportComposite()
    private let pyramid = LayerPyramid(tileBudget: 8 * 1024 * 1024, maskBudget: 2 * 1024 * 1024)
    /// What the pixels depend on besides the canvas. Solid layers can keep their storage across a mode change.
    struct State: Equatable {
        let mode: ColorMode
        let format: PixelFormat
        let layers: [[DisplayLayerState]]

        /// A changed raster or mask rules out a hit before building a second render
        /// plan for a brush dab. The full state comparison still decides every hit.
        func mayMatch(_ document: Document) -> Bool {
            guard mode == document.colorMode, format == document.pixelFormat,
                  layers.count == document.layers.count else { return false }
            guard let id = document.activeLayerID,
                  let i = document.layers.lastIndex(where: { $0.id == id }) else { return true }
            guard let root = layers[i].first, root.signature.id == id else { return false }
            let layer = document.layers[i]
            return root.tiles == layer.raster?.surface.storageRevision && root.mask == layer.mask?.revision
        }
    }
    private struct Snapshot {
        let state: State
        let source: DisplayPreviewSource
    }
    private let snapshot = Mutex<Snapshot?>(nil)

    func cached(for document: Document) -> DisplayPreviewSource? {
        try? LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            self.cachedStack(for: document)
        }
    }

    private func cachedStack(for document: Document) -> DisplayPreviewSource? {
        guard let item = snapshot.withLock({ $0 }), item.source.target.rect == document.bounds,
              item.state.mayMatch(document) else { return nil }
        let layers = DisplayLayerState.stack(RenderLayer.plan(document), light: document.globalLight)
        return item.state.layers == layers ? item.source : nil
    }

    func image(_ document: Document, compositor: Compositor) throws -> DisplayPreviewSource {
        if document.colorMode == .cmyk {
            let target = CanvasTarget.overview(document.bounds, maxSide: 512)
            return try DisplayPreviewSource(texture: compositor.renderInks(document, target: target, forCanvas: true), target: target)
        }
        try Task.checkCancellation()
        return try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.renderOverview(document, compositor: compositor)
        }
    }

    private func renderOverview(_ document: Document, compositor: Compositor) throws -> DisplayPreviewSource {
        if let cached = cachedStack(for: document) { return cached }
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        if let cached = cachedStack(for: document) { return cached }
        let target = CanvasTarget.overview(document.bounds, maxSide: 512)
        let texture = try viewport.render(document, target: target, dirty: nil, compositor: compositor,
                                          pyramid: pyramid, immutable: true)
        return DisplayPreviewSource(texture: texture, target: target)
    }

    func publish(_ source: DisplayPreviewSource, state: State) {
        snapshot.withLock { $0 = Snapshot(state: state, source: source) }
    }

    func purge() {
        lock.lock()
        defer { lock.unlock() }
        viewport.removeAll()
        pyramid.removeAll()
        snapshot.withLock { $0 = nil }
    }
}

extension Compositor {
    /// Reads the document's coarse display level and builds its histogram on the GPU.
    /// Call from a background executor. The exact CPU image APIs are `flatten` and `sample`.
    public func displayPreview(_ document: Document, maxDimension: Int) throws -> (pixels: PixelBuffer, histogram: Histogram) {
        let result = try panelPreview(document, maxDimension: maxDimension)
        return (result.display, result.histogram)
    }

    /// Keeps the histogram and sampled color in document coordinates while presenting the managed image.
    public func panelPreview(_ document: Document, maxDimension: Int) throws
        -> (encoded: PixelBuffer, display: PixelBuffer, histogram: Histogram) {
        guard !document.bounds.isEmpty, maxDimension > 0 else { return (PixelBuffer(size: .zero), PixelBuffer(size: .zero), Histogram()) }
        let (output, histogram) = try panelPixels(document, maxDimension: maxDimension, overview: context.displayOverview)
        let encoded = context.readback(output)
        guard document.convertsCompositeForDisplay else { return (encoded, encoded, histogram) }
        let transform = try context.profileDisplays.resolve(document.colorProfile, context: context)
        return try (encoded, context.readback(transform.converted(output, context: context)), histogram)
    }

    fileprivate func panelPixels(_ document: Document, maxDimension: Int, overview: DisplayOverview) throws
        -> (pixels: any MTLTexture, histogram: Histogram) {
        let source = try overview.image(document, compositor: self)
        try Task.checkCancellation()
        let size = Self.previewSize(document.size, maxDimension: maxDimension)
        let output = try context.makeCompositeTexture(size, storage: .shared)
        let command = try context.makeFrameCommand(label: "Chroma panel preview")
        let pipeline = try context.computePipeline("chroma_display_preview")
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        do {
            defer { encoder.endEncoding() }
            var ratio = SIMD2(Float(document.size.width) / Float(source.target.samplingRect.width),
                              Float(document.size.height) / Float(source.target.samplingRect.height))
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source.texture, index: 0)
            encoder.setTexture(output, index: 1)
            try encoder.setBytes(&ratio, length: MemoryLayout.size(ofValue: ratio), index: 0)
            dispatch(encoder, pipeline: pipeline, size: size)
        }
        // The GPU histogram reads the same low-resolution texture, without a CPU re-upload.
        let bins = try context.encodeHistogram(output, command: command)
        try command.complete()
        return (output, readHistogram(bins))
    }
}

/// The histogram of a document that isn't on the canvas, such as the image going into an adjustment. It is made as the
/// panels' histogram is, with its own caches, so the canvas and the panels keep theirs. Use one at a time, on a
/// background executor.
public final class HistogramReader: @unchecked Sendable {
    private let compositor = Compositor()
    private let overview = DisplayOverview()

    public init() {}

    public func read(_ document: Document, maxDimension: Int) throws -> Histogram {
        guard !document.bounds.isEmpty, maxDimension > 0 else { return Histogram() }
        return try compositor.panelPixels(document, maxDimension: maxDimension, overview: overview).histogram
    }
}
