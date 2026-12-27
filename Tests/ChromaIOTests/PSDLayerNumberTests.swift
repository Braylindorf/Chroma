import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

/// Dissolve and gradient dither scatter pixels by layer, so a layer has to come back from a PSD with the same pattern.
@Suite struct PSDLayerNumberTests {
    private static let size = IntSize(width: 32, height: 32)

    private static func dissolve(_ name: String) -> Layer {
        var layer = Layer(name: name, content: .solidColor(.black))
        (layer.blendMode, layer.opacity) = (.dissolve, 128 / 255) // PSD stores opacity in bytes.
        return layer
    }

    private static func data(_ document: Document) throws -> Data {
        var data = Data()
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("speckles.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            data = try Data(contentsOf: url)
        }
        return data
    }

    /// The same file with every layer number replaced, or renamed to a record without meaning when `numbers` runs out.
    private static func renumbered(_ file: Data, _ numbers: [UInt32]) throws -> Data {
        var result = file, start = file.startIndex, next = numbers[...]
        while let tag = result.range(of: Data("8BIMlyid".utf8), in: start..<result.endIndex) {
            if let number = next.popFirst() { result.replaceBE(tag.upperBound + 4, with: number) }
            else { result.replaceSubrange(tag.lowerBound + 4..<tag.upperBound, with: Data("lnsr".utf8)) }
            start = tag.upperBound
        }
        return result
    }

    private static func speckles(_ document: Document, _ index: Int) -> [Bool] {
        var only = document
        only.layers = [document.allLayers[index]]
        let composite = CPUComposite(only)
        return (0..<size.width * size.height).map { composite.pixel(at: IntPoint(x: $0 % size.width, y: $0 / size.width)).w > 0.5 }
    }

    private static func agreement(_ a: [Bool], _ b: [Bool]) -> Double {
        Double(zip(a, b).filter { $0 == $1 }.count) / Double(a.count)
    }

    @Test func specklesStayInPlaceThroughASaveAndEveryReopen() throws {
        let document = Document(size: Self.size, layers: [Self.dissolve("One"), .group("Group", children: [Self.dissolve("Two")])])
        let file = try Self.data(document)
        let first = try PSDReader.read(file), second = try PSDReader.read(file), saved = try PSDReader.read(Self.data(first))
        for index in [0, 2] {
            let expected = Self.speckles(document, index)
            #expect(Self.speckles(first, index) == expected)
            #expect(Self.speckles(second, index) == expected)
            #expect(Self.speckles(saved, index) == expected)
        }
        #expect(Set((first.allLayers + second.allLayers).map(\.id)).count == 6, "layer IDs stay unique across documents")
    }

    @Test func aGradientKeepsItsDither() throws {
        var fill = GradientFill()
        fill.dither = true
        let document = Document(size: IntSize(width: 700, height: 4), layers: [Layer(name: "Sky", content: .gradientFill(fill))])
        let file = try Self.data(document)
        func row(_ document: Document) -> [SIMD4<Float>] {
            let composite = CPUComposite(document)
            return (0..<700).map { composite.pixel(at: IntPoint(x: $0, y: 2)) }
        }
        let first = row(try PSDReader.read(file))
        #expect(first == row(try PSDReader.read(file)))
        #expect(first == row(document))
    }

    /// Files from other applications number their layers from 1. Files without numbers, or with one number
    /// twice, fall back to the order of the layers.
    @Test(arguments: [[3, 4], [], [3], [7, 7], [0, 0], [0x7FFF_FFFF, 1], [0xFFFF_FFF0, 2],
                      [3, 0x8000_0003], [0x8000_0000, 1]] as [[UInt32]])
    func theFileDecidesThePattern(_ numbers: [UInt32]) throws {
        let document = Document(size: Self.size, layers: [Self.dissolve("One"), Self.dissolve("Two")])
        let file = try Self.renumbered(Self.data(document), numbers)
        let first = try PSDReader.read(file), second = try PSDReader.read(file), saved = try PSDReader.read(Self.data(first))
        for index in 0..<2 {
            #expect(Self.speckles(first, index) == Self.speckles(second, index))
            #expect(Self.speckles(first, index) == Self.speckles(saved, index))
        }
        #expect(first.layers[0].id != first.layers[1].id)
        #expect((0.4...0.6).contains(Self.agreement(Self.speckles(first, 0), Self.speckles(first, 1))), "the two layers share a pattern")
    }

    /// The reader tells the writer's own vector masks by the records around them, and the number is one of those. It then
    /// takes the plane they start from as stated instead of asking for Save As.
    @Test(arguments: [false, true], [PathOperation.combine, .subtract])
    func numberedLayersKeepTheirVectorMasks(_ startsFilled: Bool, _ operation: PathOperation) throws {
        let corners = [CGPoint(x: 4, y: 4), CGPoint(x: 28, y: 4), CGPoint(x: 28, y: 20), CGPoint(x: 4, y: 20)]
        var path = VectorPath(name: "Mask", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true, operation: operation)])
        path.initialFill = startsFilled
        let tile = Pattern(name: "Tile", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        var layers = [Layer]()
        for content in [LayerContent.solidColor(.black), .gradientFill(GradientFill()), .patternFill(PatternFill(pattern: tile))] {
            for (fill, knockout) in [(Float(1), LayerKnockout.none), (0.6, .none), (0.6, .shallow)] {
                var layer = Layer(name: "Layer \(layers.count)", content: content)
                layer.vectorMask = try #require(VectorMask(path: path))
                (layer.fillOpacity, layer.knockout, layer.locks) = (fill, knockout, layers.count % 2 == 0 ? .position : [])
                layers.append(layer)
            }
        }
        let file = try Self.data(Document(size: Self.size, layers: [.group("Group", children: layers)]))
        let opened = try PSDReader.readForEditing(file, labProfile: { _ in .sRGB }, labConversion: .init())
        #expect(opened.canSaveInPlace)
        let read = try #require(opened.document.layers.first?.children)
        #expect(read.map(\.id.patternSeed) == layers.map { $0.id.patternSeed & 0x7FFF_FFFF })
        for (layer, original) in zip(read, layers) {
            let mask = try #require(layer.vectorMask)
            #expect(mask.path.startsFilled == startsFilled && mask.path.subpaths.map { $0.operation ?? .combine } == [operation])
            #expect(layer.kind == original.kind && layer.knockout == original.knockout)
            let after = CPUComposite(Document(size: Self.size, layers: [layer])), before = CPUComposite(Document(size: Self.size, layers: [original]))
            for point in [IntPoint(x: 1, y: 1), IntPoint(x: 16, y: 10), IntPoint(x: 30, y: 30)] {
                #expect(abs(after.pixel(at: point).w - before.pixel(at: point).w) < 0.003, "\(original.name) at \(point)")
            }
        }
    }

    @Test func writtenNumbersArePositiveAndUnique() throws {
        let old = try #require(UUID(uuidString: "F0000001-0000-4000-8000-000000000001"))
        var layers = [Self.dissolve("Old"), Self.dissolve("Old copy"), Self.dissolve("New"), .group("Group", children: [Self.dissolve("Inside")])]
        layers[0].id = LayerID(raw: old)
        #expect(layers[0].id.patternSeed == 0xF000_0001)
        layers[1].id = LayerID(raw: try #require(UUID(uuidString: "70000001-0000-4000-8000-000000000001")))
        let file = try Self.data(Document(size: Self.size, layers: layers))
        var numbers: [UInt32] = [], start = file.startIndex
        while let tag = file.range(of: Data("8BIMlyid".utf8), in: start..<file.endIndex) {
            numbers.append(file.beWord(tag.upperBound + 4, as: UInt32.self))
            start = tag.upperBound
        }
        #expect(numbers.count == 5 && Set(numbers).count == 5)
        #expect(numbers.allSatisfy { (1..<1 << 31).contains($0) })
    }
}
