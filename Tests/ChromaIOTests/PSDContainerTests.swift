import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDContainerTests {
    @Test(arguments: [false, true])
    func automaticallyWritesLargeDocument(sixteenBit: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("wide.psd")
            let canvas = PixelBuffer(width: 30_001, height: 2, fill: .black)
            let fg = PixelBuffer(width: 3, height: 2, fill: .white)
            let layer = Layer.pixels("Right edge", buffer: fg, at: IntPoint(x: 29_998, y: 0))
            let doc = Document(size: canvas.size, layers: [layer])
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            try DocumentIO.writePSD(doc, flattened: canvas, options: options, to: url)
            var file = ByteReader(try Data(contentsOf: url))
            #expect(try file.tag() == "8BPS")
            #expect(try file.u16() == 2)
            try file.skip(20)
            try file.skip(file.u32())
            try file.skip(file.u32())
            var layerAndMask = try file.section(file.u64())
            if sixteenBit {
                #expect(try layerAndMask.u64() == 0)
                #expect(try layerAndMask.u32() == 0)
                #expect(try layerAndMask.tag() == "8BIM")
                #expect(try layerAndMask.tag() == "Lr16")
            }
            var info = try layerAndMask.section(layerAndMask.u64())
            #expect(try info.u16() == 1)
            try info.skip(16)
            #expect(try info.u16() == 4)
            #expect(try info.i16() == -1)
            #expect(try info.u64() == 14) // Compression, two UInt32 row lengths, and two PackBits runs.

            let read = try DocumentIO.read(from: url)
            #expect(read.size == canvas.size)
            #expect(read.layers.map(\.name) == [layer.name])
            #expect(read.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 30_000, y: 0)) == RGBA.white.premultiplied)
        }
    }

    @Test func writesLinkedMaskInDocumentCoordinates() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("linked-mask.psd")
            let pixels = PixelBuffer(width: 10, height: 10, fill: .white)
            var layer = Layer.pixels("Masked", buffer: pixels, at: IntPoint(x: 3, y: 5))
            let origin = IntPoint(x: 4, y: 7)
            let mask = LayerMask(size: IntSize(width: 3, height: 2), fill: 128, origin: origin)
            layer.mask = mask
            try DocumentIO.writePSD(Document(size: pixels.size, layers: [layer]), flattened: pixels, to: url)
            var file = ByteReader(try Data(contentsOf: url))
            try file.skip(26)
            try file.skip(file.u32())
            try file.skip(file.u32())
            var layerAndMask = try file.section(file.u32())
            var layerInfo = try layerAndMask.section(layerAndMask.u32())
            try layerInfo.skip(2 + 16) // Record count and bounds.
            let channels = try layerInfo.u16()
            try layerInfo.skip(channels * 6 + 12) // Channel table, blend, opacity, and flags.
            var extra = try layerInfo.section(layerInfo.u32())
            var maskInfo = try extra.section(extra.u32())
            #expect(try maskInfo.i32() == origin.y)
            #expect(try maskInfo.i32() == origin.x)
            try maskInfo.skip(9)
            #expect(try maskInfo.u8() & 1 == 1)
            #expect(try DocumentIO.read(from: url).activeLayer?.mask?.origin == origin)
        }
    }

    @Test func deterministicTruncationsAndFlips() throws {
        try withIOTestDirectory { directory in
            let pixels = PixelBuffer(width: 3, height: 2, fill: .white)
            var layer = Layer.pixels("Fuzz seed", buffer: pixels)
            layer.style = configuredStyle()
            let doc = Document(size: pixels.size, layers: [layer])
            for ext in ["psd", "chroma"] {
                let url = directory.appendingPathComponent("fuzz.\(ext)")
                if ext == "psd" { try DocumentIO.writePSD(doc, flattened: pixels, to: url) }
                else { try DocumentIO.writeNative(doc, to: url) }
                let seed = try Data(contentsOf: url)
                var random = UInt64(0xd48176493e3751)
                func next() -> UInt64 {
                    random = random &* 6_364_136_223_846_793_005 &+ 1
                    return random >> 32
                }
                for _ in 0..<96 {
                    let end = Int(next() % UInt64(seed.count))
                    try seed.prefix(end).write(to: url)
                    #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
                }
                for _ in 0..<256 {
                    var bytes = seed
                    let index = Int(next() % UInt64(seed.count))
                    bytes[index] ^= UInt8(1 << (next() % 8))
                    try bytes.write(to: url)
                    do { _ = try DocumentIO.read(from: url) }
                    catch is IOError { }
                    catch { Issue.record("Unexpected mutated \(ext) error: \(error)") }
                }
            }
        }
    }
}
