import ChromaCore
import ChromaRender
import ChromaTools

extension EditorSession {
    public func contentAwareCompositeSource() -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        contentAwareCompositeSource(for: document)
    }

    public func contentAwareCompositeSource(for snapshot: Document) -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        { region in
            try Compositor().samplePrecise(snapshot, in: region).colors
        }
    }

    func fillSelectionContentAware(sampleAllLayers: Bool = false, opacity: Float = 1, blendMode: BlendMode = .normal) {
        guard opacity > 0 else { return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        ContentAwareTools.fillSelection(in: self, sampleAllLayers: sampleAllLayers, opacity: opacity, blendMode: blendMode)
    }
}
