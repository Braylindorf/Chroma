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

extension LayerTreeStackTests {
    @Test func nestedWorkerEditsAndInkRows() async throws {
        try await Task.detached {
            let pixels = PixelBuffer(width: 2, height: 2, fill: .white)
            var leaf = Layer.pixels("Paint", buffer: pixels)
            leaf.mask = LayerMask(size: pixels.size, fill: 255)
            let id = leaf.id
            for _ in 0..<255 { leaf = .group("Group", children: [leaf]) }
            var doc = Document(size: pixels.size, layers: [leaf])
            #expect(doc.indexPath(of: id) == Array(repeating: 0, count: 256))
            #expect(doc.updateLayer(id) { $0.name = "Nested" })
            #expect(doc.layer(id)?.name == "Nested")
            var gray = doc
            gray.convertColorMode(to: .grayscale, depth: .thirtyTwo)
            #expect(gray.layer(id)?.raster?.surface.format == .rgba32f)
            var words = doc
            words.convertPixelFormat(to: .rgba16u)
            #expect(words.layer(id)?.mask?.is16Bit == true)
            let inks = try doc.convertedInks(profile: .generic(), format: .cmyk8)
            #expect(inks.mergedInks(at: .zero).alpha == 1)
            #expect(try !inks.rasterizingInks(in: doc.bounds).tiles.isEmpty)
            let rgb = try inks.convertedFromInks(toRGBAt: .eight)
            #expect(rgb.layer(id)?.raster?.pixel(atDocument: .zero).w == 1)
            #expect(doc.layer(id)?.mask?.is16Bit == false)
        }.value
    }
}
