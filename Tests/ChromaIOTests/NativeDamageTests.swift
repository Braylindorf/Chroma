import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import Testing

/// A `.chroma` file with a number that no save writes is refused, or opens without the damaged part. It never traps.
@Suite struct NativeDamageTests {
    private static let size = IntSize(width: 40, height: 30)

    private func document(format: PixelFormat = .rgba8) -> Document {
        var buffer = PixelBuffer(width: 40, height: 30)
        buffer.fill(RGBA(r: 1, g: 0, b: 0))
        var layer = Layer.pixels("Paint", buffer: buffer, at: .zero, format: format)
        layer.mask = LayerMask(size: Self.size, fill: 200)
        var doc = Document(size: Self.size, pixelFormat: format, layers: [layer])
        doc.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 20, height: 10)), Slice(rect: IntRect(x: 20, y: 0, width: 20, height: 10))]
        var selection = GrayBuffer(size: Self.size)
        for i in 0..<100 { selection.data[i] = 255 }
        doc.selection = Selection(mask: selection)
        return doc
    }

    /// Writes the document, changes its manifest and reads it back.
    private func reading(from original: Document? = nil, _ change: (inout [String: Any]) throws -> Void) throws -> Document {
        var read: Document?
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("a.chroma")
            try DocumentIO.writeNative(original ?? document(), to: url)
            let bytes = try Data(contentsOf: url)
            var manifest = try NativeAnnotationsTests.manifest(url)
            try change(&manifest)
            let json = try JSONSerialization.data(withJSONObject: manifest)
            var reader = ByteReader(bytes)
            try reader.skip(12)
            let offset = try reader.u64(), length = try reader.u64()
            var data = Data(bytes.prefix(20))
            data.appendBE(UInt64(json.count))
            data.append(bytes[28..<offset])
            data.append(json)
            data.append(bytes[(offset + length)...])
            read = try NativeDocument.read(data)
        }
        return try #require(read)
    }

    private func isRefused(_ change: (inout [String: Any]) throws -> Void) throws -> Bool {
        do {
            _ = try reading(change)
            return false
        } catch IOError.corrupt { return true }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func anUnchangedManifestReads(format: PixelFormat) throws {
        let original = document(format: format)
        let read = try reading(from: original) { _ in }
        #expect(read.slices.count == 2 && read.selection?.mask == original.selection?.mask && read.layers.first?.mask != nil)
    }

    @Test(arguments: [(4_000_000_000, 4_000_000_000), (Int.max, 1), (-1, 5), (500_000_000, 500_000_000)])
    func aCanvasOutOfRangeIsRefused(_ width: Int, _ height: Int) throws {
        #expect(try isRefused { $0["size"] = ["width": width, "height": height] })
    }

    /// Turning a canvas by an angle grows it past what the size dialogs allow. Whatever can be saved opens again.
    @Test(arguments: [IntSize(width: 320_026, height: 320_026), IntSize(width: 1 << 20, height: 1 << 20), IntSize(width: 1 << 20, height: 1 + 1 << 20)])
    func aCanvasThatSavesOpensAgain(size: IntSize) throws {
        let layer = Layer.pixels("Dot", buffer: PixelBuffer(width: 9, height: 9, fill: .white), at: IntPoint(x: 200, y: 200), format: .rgba8)
        let document = Document(size: size, layers: [layer])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        do { try DocumentIO.writeNative(document, to: url) }
        catch IOError.writeFailed {
            #expect(size.height > 1 << 20 && !FileManager.default.fileExists(atPath: url.path))
            return
        }
        let read = try DocumentIO.read(from: url)
        #expect(read.size == size && read.layers.first?.raster?.pixel(atDocument: IntPoint(x: 204, y: 204)) == SIMD4(1, 1, 1, 1))
    }

    @Test func aMaskOutOfRangeIsRefused() throws {
        #expect(try isRefused { manifest in
            var layers = try #require(manifest["layers"] as? [[String: Any]])
            var mask = try #require(layers[0]["mask"] as? [String: Any])
            mask["origin"] = ["x": Int.max - 1, "y": 0]
            layers[0]["mask"] = mask
            manifest["layers"] = layers
        })
    }

    @Test func duplicateLayerIDsAreRefusedAcrossGroupsBeforeOpeningOrReplacingAFile() throws {
        let child = Layer.pixels("Child")
        let group = Layer.group("Group", children: [child])
        let original = Document(size: Self.size, layers: [group, Layer.pixels("Other")])
        do {
            _ = try reading(from: original) { manifest in
                var layers = try #require(manifest["layers"] as? [[String: Any]])
                layers[1]["id"] = ["raw": child.id.raw.uuidString]
                manifest["layers"] = layers
            }
            Issue.record("Opened a document with duplicate layer IDs")
        } catch IOError.corrupt {}

        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("original.chroma")
            try DocumentIO.writeNative(original, to: url)
            let bytes = try Data(contentsOf: url)
            var invalid = original
            invalid.layers[1].id = child.id
            #expect(throws: IOError.self) { try DocumentIO.writeNative(invalid, to: url) }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test(arguments: [["x": Int.max, "y": 0, "width": 10, "height": 10], ["x": 0, "y": 0, "width": 10, "height": Int.max],
                      ["x": 0, "y": Int.min, "width": 10, "height": 10], ["x": 0, "y": 0, "width": -10, "height": 10]])
    func aSliceOutOfRangeIsLeftOut(_ rect: [String: Int]) throws {
        let read = try reading { manifest in
            var slices = try #require(manifest["slices"] as? [[String: Any]])
            slices[0]["rect"] = rect
            manifest["slices"] = slices
        }
        #expect(read.slices.map(\.rect) == [IntRect(x: 20, y: 0, width: 20, height: 10)])
    }

    @Test(arguments: [1e30, 0, -72])
    func anUnusableResolutionFallsBack(_ resolution: Double) throws {
        #expect(try reading { $0["resolution"] = resolution }.resolution == 72)
    }

    @Test(arguments: [(PixelFormat.rgba8, false), (.rgba16u, false), (.rgba16u, true)])
    func aSelectionOfAnotherCanvasIsLeftOut(format: PixelFormat, wordMask: Bool) throws {
        var original = document(format: format)
        if wordMask { original.layers[0].mask?.promoteTo16Bit() }
        let read = try reading(from: original) { manifest in
            var selection = try #require(manifest["selection"] as? [String: Any])
            selection["size"] = ["width": 30, "height": 40]
            manifest["selection"] = selection
        }
        #expect(read.selection == nil && read.layers.count == 1 && read.pixelFormat == format)
        #expect(read.layers.first?.mask?.size == Self.size)
        #expect(read.layers.first?.raster?.pixel(atDocument: .zero) == SIMD4(1, 0, 0, 1))
    }

    @Test func saveOmitsASelectionOfAnotherCanvas() throws {
        var original = document(format: .rgba16u)
        original.selection = .all(IntSize(width: 30, height: 40))
        let read = try reading(from: original) { manifest in
            #expect(manifest["selection"] == nil)
        }
        #expect(read.selection == nil && read.layers.count == 1)
    }

    @Test func aMissingSelectionCannotLeaveUnreferencedChunks() throws {
        #expect(throws: IOError.self) {
            try reading(from: document(format: .rgba16u)) { $0.removeValue(forKey: "selection") }
        }
    }

    /// Text placed where no raster can be draws nothing.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func textOutOfRangeDrawsNothing(_ format: PixelFormat) {
        for point in [CGPoint(x: 1e19, y: 0), CGPoint(x: 0, y: -1e19), CGPoint(x: 4e9, y: 0)] {
            let text = TextContent(string: "Far", origin: point)
            #expect(TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: format).surface.tiles.isEmpty)
        }
    }
}
