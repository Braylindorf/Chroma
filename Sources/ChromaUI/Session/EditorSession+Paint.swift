import ChromaCore
import ChromaRender
import Synchronization

extension EditorSession {
    public var paintPattern: Pattern? { (app.patternStore ?? .shared).selectedPattern }

    public func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource {
        retouchCompositeSource(for: document)
    }

    public func retouchCompositeSource(for snapshot: Document) -> @Sendable () throws -> any CompositeBandSource {
        return { try Compositor.exportSource(for: snapshot) }
    }

    /// The whole visible image, for commands that read all of it. It is the one `compositeImage()` keeps for a moment, or
    /// the worker composites the document as it is now with its own rendering state.
    public func paintCompositeSource() -> @Sendable () -> PixelBuffer {
        finishReleasedPaint()
        if let cached = compositeCache, cached.revision == structureRevision {
            let image = cached.image
            return { image }
        }
        return paintCompositeSource(for: document)
    }

    public func paintCompositeSource(for snapshot: Document) -> @Sendable () -> PixelBuffer {
        return { Compositor().flatten(snapshot) }
    }

    /// The visible image as it is now, for a stroke that reads the parts it touches.
    public func paintCompositeRegions() -> @Sendable (IntRect) throws -> PixelBuffer {
        finishReleasedPaint()
        return paintCompositeRegions(for: document)
    }

    public func paintCompositeRegions(for snapshot: Document) -> @Sendable (IntRect) throws -> PixelBuffer {
        PaintRegionCompositor(snapshot).read
    }

    public func compositeColorSampler(for snapshot: Document) -> (@Sendable (IntRect) throws -> RGBA?)? {
        PaintRegionCompositor(snapshot).meanColor
    }

    public func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)? {
        guard document.exact16BitEditingUnavailableReason != nil else { return nil }
        finishReleasedPaint()
        return exactCompositeSource(for: document)
    }

    public func exactCompositeSource(for snapshot: Document) -> (@Sendable (IntRect) throws -> RasterContent)? {
        guard snapshot.exact16BitEditingUnavailableReason != nil, snapshot.exactCompositeReason == nil else { return nil }
        return { try Compositor().rasterizingExact16(snapshot, region: $0) }
    }
}

/// Composites parts of one document with rendering state of its own, so a later part reuses the effects of an earlier one.
nonisolated private final class PaintRegionCompositor: Sendable {
    private let document: Document
    private let compositor = Mutex<Compositor?>(nil)

    init(_ document: Document) { self.document = document }

    @Sendable func read(_ rect: IntRect) throws -> PixelBuffer {
        try withCompositor { try $0.sample(document, in: rect) }
    }

    @Sendable func meanColor(_ rect: IntRect) throws -> RGBA? {
        try withCompositor { try $0.meanCompositeColor(document, in: rect) }
    }

    private func withCompositor<T: Sendable>(_ body: (Compositor) throws -> T) rethrows -> T {
        try compositor.withLock { compositor in
            let current = compositor ?? Compositor()
            compositor = current
            return try body(current)
        }
    }
}
