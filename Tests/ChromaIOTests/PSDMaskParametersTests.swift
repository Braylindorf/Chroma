import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDMaskParametersTests {
    @Test func readsDensityFromLayerMaskData() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 8, height: 8)
            let pixels = PixelBuffer(width: 8, height: 8, fill: .white)
            var layer = Layer.pixels("Subject", buffer: pixels)
            layer.mask = LayerMask(size: size, fill: 0)
            let url = directory.appendingPathComponent("density.psd")
            try DocumentIO.writePSD(Document(size: size, layers: [layer]), flattened: pixels, to: url)
            var file = try Data(contentsOf: url)
            var header = ByteReader(file)
            try header.skip(26)
            try header.skip(header.u32())
            try header.skip(header.u32())
            var record = try header.section(header.u32())
            try record.skip(6) // Layer info length and layer count.
            try record.skip(16)
            try record.skip(record.u16() * 6 + 12) // Channel records and layer flags.
            var extra = try record.section(record.u32())
            let mask = try extra.section(extra.u32())
            try #require(mask.remaining == 20)
            // Bit 4 announces the parameter flags. Bit 0 supplies one density byte.
            file.replaceSubrange((mask.offset + 17)..<mask.end, with: [16, 1, 128])
            try file.write(to: url)

            let reopened = try DocumentIO.read(from: url)
            let alpha = CPUComposite(reopened).pixel(at: .zero).w
            #expect(abs(alpha - 127.0 / 255) < 0.005)
            #expect(reopened.layers.first?.mask?.value(atDocument: .zero) == 0)
        }
    }
}

extension PSDMaskParametersTests {
    @Test(arguments: ["chroma", "psd", "psb"])
    func maskSettingsRoundTrip(format: String) throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 12, height: 12)
            let pixels = PixelBuffer(width: 12, height: 12, fill: .white)
            var layer = Layer.pixels("Subject", buffer: pixels)
            var mask = LayerMask(size: size, fill: 0)
            mask.buffer[5, 6] = 211
            mask.adjustments = MaskAdjustments(density: 87.0 / 255, feather: 6.25)
            layer.mask = mask
            let anchors = [CGPoint(x: 2, y: 2), CGPoint(x: 9, y: 2), CGPoint(x: 9, y: 10), CGPoint(x: 2, y: 10)]
            let path = VectorPath(name: "Outline", subpaths: [
                Subpath(anchors: anchors.map { PathAnchor($0) }, isClosed: true)
            ])
            layer.vectorMask = try #require(VectorMask(path: path))
            layer.vectorMask?.adjustments = MaskAdjustments(density: 201.0 / 255, feather: 12.5)
            let doc = Document(size: size, layers: [layer])
            let url = directory.appendingPathComponent("masks.\(format)")
            if format == "chroma" { try DocumentIO.writeNative(doc, to: url) }
            else { try DocumentIO.writePSD(doc, flattened: pixels, to: url) }

            let copy = try DocumentIO.read(from: url)
            let loaded = try #require(copy.layers.first)
            #expect(loaded.mask?.buffer == mask.buffer)
            #expect(loaded.mask?.adjustments == mask.adjustments)
            #expect(loaded.vectorMask?.adjustments == layer.vectorMask?.adjustments)
            #expect(loaded.vectorMask?.path.subpaths.count == 1)
        }
    }

    /// A reader that doesn't know the settings has to refuse the file, so they only count with their feature.
    @Test(arguments: [false, true])
    func settingsWithoutTheirFeatureAreRejected(vector: Bool) throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 12, height: 12)
            var layer = Layer.pixels("Subject", buffer: PixelBuffer(width: 12, height: 12, fill: .white))
            let settings = MaskAdjustments(density: 0.5, feather: 3)
            if vector {
                let anchors = [CGPoint(x: 2, y: 2), CGPoint(x: 9, y: 2), CGPoint(x: 9, y: 10)].map { PathAnchor($0) }
                layer.vectorMask = VectorMask(path: VectorPath(name: "Outline", subpaths: [Subpath(anchors: anchors, isClosed: true)]))
                layer.vectorMask?.adjustments = settings
            } else {
                layer.mask = LayerMask(size: size, fill: 128)
                layer.mask?.adjustments = settings
            }
            let url = directory.appendingPathComponent("mask.chroma")
            try DocumentIO.writeNative(Document(size: size, layers: [layer]), to: url)
            let bytes = try Data(contentsOf: url)
            // Names of one length, so the manifest keeps its size.
            let name = Data("mask-adjustments".utf8), other = Data("pattern-overlays".utf8)
            var stripped = bytes
            stripped.replaceSubrange(try #require(bytes.range(of: name)), with: other)
            #expect(throws: Never.self) { try NativeDocument.read(bytes) }
            #expect(throws: IOError.self) { try NativeDocument.read(stripped) }
        }
    }

    @Test func clampsHostileFeatherAndRejectsTruncation() throws {
        var data = Data([10])
        data.appendBE(Double.infinity.bitPattern)
        data.appendBE(Double.nan.bitPattern)
        var bytes = ByteReader(data)
        let parsed = try PSDMaskParameters.read(&bytes)
        #expect(parsed.pixel.feather == 1000)
        #expect(parsed.vector.feather == 0)
        var truncated = ByteReader(data.dropLast())
        #expect(throws: (any Error).self) { try PSDMaskParameters.read(&truncated) }
    }
}
