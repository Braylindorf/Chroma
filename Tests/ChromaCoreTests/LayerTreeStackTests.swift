import ChromaCore
import Testing

@Suite struct LayerTreeStackTests {
    @Test func emptyDocumentNeedsNoWorker() throws {
        var doc = Document(size: IntSize(width: 8, height: 8))
        doc.layers.removeAll()
        #expect(try !LayerTreeStack.needsWorker(doc))
    }

    @Test func depthChecksIncludeHiddenAndEmptyGroupsAfterDirectEdits() throws {
        let leaf = Layer.pixels("Paint")
        func nested(_ count: Int) -> Layer {
            var layer = leaf
            for _ in 0..<count { layer = .group("Group", children: [layer]) }
            return layer
        }
        var doc = Document(size: IntSize(width: 8, height: 8), layers: [leaf])
        #expect(try !LayerTreeStack.needsWorker(doc))
        doc.layers = [nested(4)]
        doc.updateLayer(leaf.id) { $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: .zero) } }
        #expect(try !LayerTreeStack.needsWorker(doc))
        doc.updateLayer(leaf.id) { $0 = .group("Empty") }
        #expect(try LayerTreeStack.needsWorker(doc))
        doc.layers[0].isVisible = false
        doc.layers[0].withChildren { $0 = [nested(254)] }
        #expect(try LayerTreeStack.needsWorker(doc))
        doc.layers[0].withChildren { $0.append(nested(255)) }
        #expect(throws: (any Error).self) { try LayerTreeStack.needsWorker(doc) }
        doc.layers[0].withChildren { $0.removeAll() }
        #expect(try !LayerTreeStack.needsWorker(doc))
    }
}
