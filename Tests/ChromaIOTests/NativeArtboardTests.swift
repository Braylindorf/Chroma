import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativeArtboardTests {
    @Test func roundTripKeepsRectColorOrderAndSelection() throws {
        try withIOTestDirectory { folder in
            let child = Layer.pixels("Child", buffer: PixelBuffer(width: 2, height: 2, fill: .black))
            let board = Layer.artboard("Hero ✨", Artboard(rect: IntRect(x: 2, y: 3, width: 10, height: 9),
                                                         background: .color(RGBA(r: 0.2, g: 0.5, b: 0.7, a: 0.5))),
                                       children: [child])
            let group = Layer.group("Normal group")
            let doc = Document(size: IntSize(width: 32, height: 32), layers: [group, board])
            let url = folder.appendingPathComponent("artboards.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let manifest = try NativeAnnotationsTests.manifest(url)
            let layers = try #require(manifest["layers"] as? [[String: Any]])
            #expect(layers[0]["artboard"] == nil && layers[1]["artboard"] != nil)
            let read = try DocumentIO.read(from: url)
            #expect(read.layers.map(\.id) == [group.id, board.id])
            #expect(read.layers.last?.name == "Hero ✨")
            #expect(read.layers.last?.artboard == board.artboard)
            #expect(read.parentID(of: child.id) == board.id)
            #expect(read.activeLayerID == board.id)
        }
    }

    @Test func noArtboardFieldForOrdinaryDocumentsAndInvalidGeometryRefused() throws {
        try withIOTestDirectory { folder in
            let group = Layer.group("Plain", children: [.pixels("Pixels")])
            var doc = Document(size: IntSize(width: 12, height: 12), layers: [group])
            let url = folder.appendingPathComponent("plain.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let manifest = try NativeAnnotationsTests.manifest(url)
            let layers = try #require(manifest["layers"] as? [[String: Any]])
            #expect(layers.allSatisfy { $0["artboard"] == nil })
            #expect(try DocumentIO.read(from: url).layers.first?.artboard == nil)
            let invalid = Layer.artboard("Overflow", Artboard(rect: IntRect(x: Int.max, y: 0, width: 10, height: 10)))
            doc.layers = [invalid]
            #expect(throws: IOError.self) { try DocumentIO.writeNative(doc, to: url) }
            doc.layers = [.group("Parent", children: [.artboard("Nested", Artboard(rect: doc.bounds))])]
            #expect(throws: IOError.self) { try DocumentIO.writeNative(doc, to: url) }
        }
    }
}
