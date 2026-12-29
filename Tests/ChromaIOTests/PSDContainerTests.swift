import ChromaCore
import Foundation
import Synchronization
import Testing
@testable import ChromaIO

@Suite struct PSDContainerTests {
    @Test(arguments: [29_999, 30_000, 30_001], [false, true])
    func containerBoundary(length: Int, tall: Bool) throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: tall ? 2 : length, height: tall ? length : 2)
            let format: ExportFormat = length > 30_000 ? .psb : .psd
            #expect((ExportFormat.psd.unavailableReason(in: .rgb, size: size) != nil) == (format == .psb))
            #expect(ExportFormat.psb.unavailableReason(in: .rgb, size: size) == nil)
            let url = directory.appending(path: "Poster." + format.fileExtension)
            try DocumentIO.writePSD(Document(size: size), flattened: PixelBuffer(width: size.width, height: size.height, fill: .white), to: url)
            #expect(try Data(contentsOf: url)[5] == (format == .psb ? 2 : 1))
            let read = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            #expect(read.document.size == size && read.canSaveInPlace)
        }
    }

    @Test(arguments: [8, 16, 32])
    func oversizedRGBLayerStopsReadingRows(depth: Int) throws {
        try withIOTestDirectory { directory in
            let channel = directory.appending(path: "Channel")
            try Data().write(to: channel)
            let file = try FileHandle(forWritingTo: channel)
            defer { try? file.close() }
            let rows = 120_000
            let reads = Mutex(0)
            let limit: UInt64 = 256 * 1024
            DocumentIO.$psdByteLimit.withValue(limit) {
                #expect(throws: PSDSizeLimit.bytes) {
                    _ = try PSDChannelWriter.writeLayer(to: file, rowBytes: 512, rows: rows, depth: depth, large: false) { _, row, bytes in
                        reads.withLock { $0 += 1 }
                        // Reproducible changing samples exercise PackBits and predicted ZIP.
                        var state = UInt32(row + 1)
                        for i in bytes.indices {
                            state = state &* 1_664_525 &+ 1_013_904_223
                            bytes[i] = UInt8(state >> 24)
                        }
                    }
                }
            }
            let count = reads.withLock { $0 }
            #expect(count > 0 && count < rows)
            #expect(try file.offset() <= limit)
        }
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func oversizedLabLayerStopsSpooling(depth: BitDepth) throws {
        var document = Document(size: .init(width: 16, height: 256))
        document.colorMode = .lab
        document.bitDepth = depth
        let layout = try PSDColorLayout(document: document, options: .init())
        var lastRow = 0
        DocumentIO.$psdByteLimit.withValue(16) {
            #expect(throws: PSDSizeLimit.bytes) {
                _ = try PSDMergedChannels(labLayer: document.bounds, layout: layout, large: false, startingAt: 0) { _, row in
                    lastRow = row
                    return .white
                }
            }
        }
        #expect(lastRow < document.size.height - 1)
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func byteCeilingProtectsDestination(depth: BitDepth) throws {
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Layered.psd")
            let format = ColorMode.rgb.pixelFormat(for: depth)
            let pixels = PixelBuffer(width: 64, height: 64, fill: .white)
            let layers = (0..<3).map { Layer.pixels("Layer \($0)", buffer: pixels, format: format) }
            let document = Document(size: pixels.size, pixelFormat: format, layers: layers)
            func write(_ target: URL) throws { try DocumentIO.writePSD(document, flattened: pixels, to: target) }
            try write(url)
            let length = try Data(contentsOf: url).count
            try DocumentIO.$psdByteLimit.withValue(UInt64(length)) { try write(url) }
            let original = Data("Original".utf8)
            try original.write(to: url)
            for limit in [length - 1, length / 2, 1] {
                DocumentIO.$psdByteLimit.withValue(UInt64(limit)) {
                    #expect(throws: PSDSizeLimit.bytes) { try write(url) }
                }
                #expect(try Data(contentsOf: url) == original)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [url.lastPathComponent])
            }
            let psb = directory.appending(path: "Layered.psb")
            try DocumentIO.$psdByteLimit.withValue(1) { try write(psb) }
            #expect(try Data(contentsOf: psb)[5] == 2)
            #expect(try DocumentIO.read(from: psb).allLayers.count == layers.count)
        }
    }

    @Test(arguments: [false, true])
    func wideDocumentRequiresPSB(sixteenBit: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("wide.psb")
            let canvas = PixelBuffer(width: 30_001, height: 2, fill: .black)
            let fg = PixelBuffer(width: 3, height: 2, fill: .white)
            let layer = Layer.pixels("Right edge", buffer: fg, at: IntPoint(x: 29_998, y: 0))
            let doc = Document(size: canvas.size, layers: [layer])
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            let psd = directory.appendingPathComponent("wide.psd")
            #expect(throws: PSDSizeLimit.dimensions) {
                try DocumentIO.writePSD(doc, flattened: canvas, options: options, to: psd)
            }
            #expect(!FileManager.default.fileExists(atPath: psd.path))
            #expect(ExportFormat.allCases.map(\.rawValue).contains("psb"))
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

    @Test(arguments: [false, true])
    func writesMaskInDocumentCoordinates(linked: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("linked-mask.psd")
            let pixels = PixelBuffer(width: 10, height: 10, fill: .white)
            var layer = Layer.pixels("Masked", buffer: pixels, at: IntPoint(x: 3, y: 5))
            let origin = IntPoint(x: 4, y: 7)
            var mask = LayerMask(size: IntSize(width: 3, height: 2), fill: 128, origin: origin)
            mask.isLinked = linked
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
            let flag = maskInfo.offset
            #expect(try maskInfo.u8() & 1 == (linked ? 0 : 1))
            let original = try Data(contentsOf: url)
            for bit: UInt8 in [0, 1] {
                var copy = original
                copy[flag] = bit
                let opened = try PSDReader.read(copy)
                #expect(opened.activeLayer?.mask?.origin == origin)
                #expect(opened.activeLayer?.mask?.isLinked == (bit == 0))
            }
        }
    }

    @Test func shortGlobalMaskPaddingStaysInsideTheSection() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("padding.psd")
            let pixels = PixelBuffer(width: 3, height: 1, fill: .white)
            var hidden = Layer.pixels("Hidden", buffer: pixels)
            hidden.isVisible = false
            let doc = Document(size: pixels.size, layers: [hidden, .pixels("White", buffer: pixels)])
            try DocumentIO.writePSD(doc, flattened: pixels, to: url)
            let seed = try Data(contentsOf: url)
            var file = ByteReader(seed)
            try file.skip(26)
            try file.skip(file.u32())
            try file.skip(file.u32())
            let sectionStart = file.offset
            var body = try file.section(file.u32())
            let start = body.offset
            try body.skip(body.u32())
            let layers = seed[start..<body.offset]
            func read(_ tail: Data) throws -> (document: Document, canSaveInPlace: Bool) {
                var copy = seed.prefix(sectionStart)
                try copy.appendSized(layers + tail)
                copy.append(seed[file.offset...])
                return try PSDReader.readForEditing(copy, labProfile: { _ in .sRGB }, labConversion: .init())
            }
            var overlay = Data()
            try overlay.appendSized(Data(repeating: 1, count: 16))
            for tail in [Data(), Data(count: 2), Data(count: 4), overlay, Data([0, 1])] {
                let result = try read(tail)
                #expect(result.document.layers.map(\.isVisible) == [false, true])
                #expect(result.document.layers.last?.raster?.pixel(atDocument: .zero) == RGBA.white.premultiplied)
                #expect(result.canSaveInPlace == (tail != Data([0, 1])))
            }
            #expect(throws: IOError.self) { _ = try read(Data([0, 0, 0, 4, 1])) }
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
