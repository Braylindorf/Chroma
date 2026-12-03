import ChromaCore
import ChromaRender

extension EditorSession {
    public var paintPattern: Pattern? { (app.patternStore ?? .shared).selectedPattern }

    public func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource {
        retouchCompositeSource(for: document)
    }

    public func retouchCompositeSource(for snapshot: Document) -> @Sendable () throws -> any CompositeBandSource {
        return { try Compositor.exportSource(for: snapshot) }
    }

    /// The worker composites the pre-gesture document with its own rendering state. Successive strokes
    /// between edits reuse the session's flattened image instead of compositing again.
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
