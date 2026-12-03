import ChromaCore
import ChromaRender

extension EditorSession {
    public var paintPattern: Pattern? { PatternPresetStore.shared.selectedPattern }

    public func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource {
        let snapshot = document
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
        let snapshot = document
        return { Compositor().flatten(snapshot) }
    }

    public func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)? {
        guard document.exact16BitEditingUnavailableReason != nil else { return nil }
        finishReleasedPaint()
        let snapshot = document
        return { try Compositor().rasterizingExact16(snapshot, region: $0) }
    }
}
