import ChromaCore
import ChromaTools
import CoreGraphics
import Testing

@MainActor @Suite struct PathPaintSamplingTests {
    @Test(arguments: [false, true], [1, 50])
    func unchangedSubpathsReuseTheComposite(sampleAllLayers: Bool, count: Int) {
        let ctx = MockToolContext()
        ctx.options.paint.retouchSampleAllLayers = sampleAllLayers
        let point = Subpath(anchors: [PathAnchor(CGPoint(x: 12.5, y: 12.5))])
        let path = VectorPath(name: "No Change", subpaths: Array(repeating: point, count: count))

        PathOps.stroke(path, in: ctx, with: .blur)

        #expect(ctx.composites == (sampleAllLayers ? 1 : 0))
        #expect(ctx.actions.isEmpty)
    }

    @Test func failedSamplingDiscardsEarlierSubpaths() throws {
        let document = Document(size: IntSize(width: 64, height: 40), pixelFormat: .rgba16u, background: nil)
        let baseline = try #require(document.activeLayer?.raster?.surface.storageRevision)
        let ctx = FailingSampleContext(document, baseline: baseline)
        ctx.options.paint.retouch = BrushSettings(diameter: 5, hardness: 1)
        ctx.options.paint.retouchSampleAllLayers = true
        let contours = [12.5, 26.5].map { x in
            Subpath(anchors: [PathAnchor(CGPoint(x: x, y: 12.5))])
        }

        PathOps.stroke(VectorPath(name: "Retouch", subpaths: contours), in: ctx, with: .blur)

        #expect(ctx.messages.contains { $0.contains("sample") })
        #expect(ctx.actions.isEmpty)
        #expect(ctx.dirty.isEmpty)
        #expect(ctx.document.activeLayer?.raster?.surface.storageRevision == baseline)
    }

}

@MainActor private final class FailingSampleContext: ToolContext {
    private enum SampleError: Error { case unavailable }

    var document: Document
    let committedDocument: Document
    let baseline: UInt64
    var options = ToolOptions()
    var foregroundColor = RGBA.black
    var backgroundColor = RGBA.white
    var viewport = Viewport()
    let viewSize = CGSize.zero
    let paintTarget: PaintTarget = .pixels
    var actions: [String] = []
    var dirty: [IntRect?] = []
    var messages: [String] = []

    init(_ document: Document, baseline: UInt64) {
        self.document = document
        self.committedDocument = document
        self.baseline = baseline
    }

    func contentAwareCompositeSource(for snapshot: Document) -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        let fail = snapshot.activeLayer?.raster?.surface.storageRevision != baseline
        return { rect in
            if fail { throw SampleError.unavailable }
            return Array(repeating: SIMD4(0.4, 0.3, 0.2, 1), count: rect.area)
        }
    }

    func commit(_ actionName: String) { actions.append(actionName) }
    func invalidate(_ documentRect: IntRect?) { dirty.append(documentRect) }
    func showMessage(_ text: String) { messages.append(text) }
    func revert() { document = committedDocument }
    func compositeImage() -> PixelBuffer { PixelBuffer(size: .zero) }
    func invalidateOverlay() {}
    func beginTextEditing(layerID: LayerID) {}
    func selectTool(_ id: ToolID) {}
}
