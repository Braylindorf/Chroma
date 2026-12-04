import ChromaCore
import Darwin
import Foundation
import Testing
import zlib
@testable import ChromaIO

@Suite struct PSDZIPTests {
    // Two rows of three words, including a carry across the two bytes of a word.
    private static let words: [UInt16] = [0x1234, 0x1200, 0xffff, 0x0102, 0x0001, 0x8080]
    private static let floats: [UInt32] = [0x3f800000, 0xc0000000, 0x7fc01234, 0x7f800000, 0x40800000, 0x80000000]

    @Test(arguments: [16, 32], [false, true])
    func readsIndependentStreams(depth: Int, predicted: Bool) throws {
        let (stream, expected) = Self.fixture(depth: depth, predicted: predicted)
        var reader = ByteReader(stream)
        let rows = try PSDChannels.LayerRows(&reader, rowBytes: 3 * depth / 8, rows: 2, depth: depth, large: false)
        let actual = try rows.decode(0..<1, parallel: false) + rows.decode(1..<2, parallel: false)
        #expect(actual == expected)
    }

    @Test(arguments: [false, true])
    func opensMultiPlaneZIPComposite(predicted: Bool) throws {
        let width = 3, height = Tile.size + 1
        var expected: [UInt16] = []
        var encoded: [UInt16] = []
        for plane in 0..<2 {
            for y in 0..<height {
                let first = UInt16(plane * 113 + y * 3 + 4001)
                let row = [first, first &- 0x103, first &+ 0x611]
                expected += row
                encoded += predicted ? [row[0], row[1] &- row[0], row[2] &- row[1]] : row
            }
        }
        var file = Data("8BPS".utf8)
        file.append(contentsOf: [0, 1, 0, 0, 0, 0, 0, 0])
        file.append(Self.bigEndian([UInt16(2)]))
        file.append(Self.bigEndian([UInt32(height), UInt32(width)]))
        file.append(Self.bigEndian([UInt16(16), 1]))
        file.append(Data(count: 12)) // Mode data, resources and layer/mask section lengths.
        file.append(Self.storedZIP(Self.bigEndian(encoded), predicted: predicted))
        let document = try PSDReader.$bandBytes.withValue(1) { try PSDReader.read(file) }
        let raster = try #require(document.layers.first?.raster)
        for y in [0, Tile.size - 1, Tile.size] {
            for x in 0..<width {
                let i = y * width + x
                let value = expected[i]
                let alpha = expected[width * height + i]
                #expect(raster.exact16Pixel(at: IntPoint(x: x, y: y)) == SIMD4(value, value, value, alpha))
            }
        }
    }

    @Test func rejectsDamagedStreams() throws {
        let (stream, _) = Self.fixture(depth: 32, predicted: true)
        func decode(_ data: Data, width: Int = 3, height: Int = 2, depth: Int = 32) throws {
            var reader = ByteReader(data)
            _ = try PSDChannels.decode(&reader, width: width, height: height, count: 1, depth: depth, large: false)
        }
        for end in 0..<stream.count {
            #expect(throws: IOError.self, "truncated after \(end) bytes") { try decode(stream.prefix(end)) }
        }
        var damaged = stream
        damaged[damaged.count - 1] ^= 1
        #expect(throws: IOError.self) { try decode(damaged) }
        #expect(throws: IOError.self) { try decode(stream + [0]) }
        // A well-formed stream that holds one byte more than the rows.
        #expect(throws: IOError.self) { try decode(Self.storedZIP(Self.bigEndian(Self.floats) + [0], predicted: false)) }
        var interiorTrailingByte = stream
        interiorTrailingByte.insert(0, at: stream.count - 4)
        #expect(throws: IOError.self) { try decode(interiorTrailingByte) }
        #expect(throws: IOError.self) { try decode(stream, height: 1) }
        #expect(throws: IOError.self) { try decode(stream, height: 3) }
        #expect(throws: IOError.self) { try decode(stream, width: 96, depth: 1) }
        damaged = stream
        damaged[3] ^= 1
        #expect(throws: IOError.self) { try decode(damaged) }
    }

    // Stored final DEFLATE block with a hand-laid-out payload and a zlib wrapper.
    private static func fixture(depth: Int, predicted: Bool) -> (Data, Data) {
        let plain = depth == 16 ? bigEndian(words) : bigEndian(floats)
        let delta = depth == 16
            ? Data([0x12, 0x34, 0xff, 0xcc, 0xed, 0xff, 0x01, 0x02, 0xfe, 0xff, 0x80, 0x7f])
            : Data([0x3f, 0x81, 0xbf, 0x01, 0x80, 0xc0, 0x40, 0, 0x12, 0xee, 0, 0x34,
                    0x7f, 0xc1, 0x40, 0, 0, 0x80, 0, 0, 0, 0, 0, 0])
        return (storedZIP(predicted ? delta : plain, predicted: predicted), plain)
    }

    private static func storedZIP(_ payload: Data, predicted: Bool) -> Data {
        let length = UInt16(payload.count)
        var stream = Data([0, predicted ? 3 : 2, 0x78, 0x01, 0x01])
        stream.append(contentsOf: [length, ~length].map(\.littleEndian).withUnsafeBytes { Data($0) })
        stream.append(payload)
        let checksum = payload.withUnsafeBytes { adler32(1, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(length)) }
        stream.append(bigEndian([UInt32(checksum)]))
        return stream
    }

    private static func bigEndian<T: FixedWidthInteger>(_ values: [T]) -> Data {
        values.map(\.bigEndian).withUnsafeBytes { Data($0) }
    }

    @Test(arguments: [BitDepth.sixteen, .thirtyTwo], [false, true])
    func writesPredictedLayerSamples(depth: BitDepth, large: Bool) throws {
        let size = IntSize(width: 515, height: 519)
        let format: PixelFormat = depth == .sixteen ? .rgba16u : .rgba32f
        var raster = RasterContent(format: format)
        let colorWords = Self.words
        let colorFloats = Self.floats.map(Float.init(bitPattern:))
        if depth == .sixteen {
            raster.editExact16(in: IntRect(size: size)) { p, _ in
                let code = colorWords[(p.x + p.y) % colorWords.count]
                return SIMD4(code, code, code, 65535)
            }
        } else {
            let pixels = (0..<(size.width * size.height)).map { index in
                let code = colorFloats[(index % size.width + index / size.width) % colorFloats.count]
                return SIMD4(code, code, code, 1)
            }
            pixels.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: IntRect(size: size)) }
        }
        let document = Document(size: size, pixelFormat: format, layers: [Layer(name: "Samples", content: .pixels(raster))])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent(large ? "samples.psb" : "samples.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: size), to: url)
            let data = try Data(contentsOf: url)
            let channels = try Self.firstLayerChannels(data, depth: depth.rawValue, large: large)
            let expected = depth == .sixteen
                ? Self.bigEndian((0..<size.height).flatMap { y in (0..<size.width).map { colorWords[($0 + y) % colorWords.count] } })
                : Self.bigEndian((0..<size.height).flatMap { y in (0..<size.width).map { colorFloats[($0 + y) % colorFloats.count].bitPattern } })
            let alpha = depth == .sixteen
                ? Self.bigEndian(Array(repeating: UInt16.max, count: size.width * size.height))
                : Self.bigEndian(Array(repeating: Float(1).bitPattern, count: size.width * size.height))
            for id in [-1, 0, 1, 2] {
                let channel = try #require(channels[id])
                try #require(Array(channel.prefix(2)) == [0, 3])
                let actual = try decodePSDTestZIP(channel.dropFirst(2), width: size.width, height: size.height,
                                                  depth: depth.rawValue, predicted: true)
                #expect(actual == (id == -1 ? alpha : expected))
            }
        }
    }

    private struct ModeDepth: Sendable {
        let mode: ColorMode
        let depth: BitDepth
        static let cases = [
            Self(mode: .rgb, depth: .sixteen), Self(mode: .rgb, depth: .thirtyTwo),
            Self(mode: .grayscale, depth: .sixteen), Self(mode: .grayscale, depth: .thirtyTwo),
            Self(mode: .lab, depth: .sixteen), Self(mode: .cmyk, depth: .sixteen),
        ]
    }

    @Test(arguments: ModeDepth.cases, [false, true])
    private func roundTripLayersAndMasks(configuration: ModeDepth, large: Bool) throws {
        let mode = configuration.mode
        let depth = configuration.depth
        let size = IntSize(width: 259, height: 261)
        let bounds = IntRect(size: size)
        let format = mode.pixelFormat(for: depth)
        let maskValues = (0..<size.height).flatMap { y in (0..<size.width).map { x in UInt16(24_013 + x + 2 * y) } }
        var mask = LayerMask(size: .zero, fill: 181, origin: IntPoint(x: 2, y: -3))
        let byteMask = maskValues.map { UInt8((UInt32($0) + 128) / 257) }
        if depth == .sixteen { mask.setWordBuffer(GrayMask16(size: size, data: maskValues)) }
        else { mask.buffer = GrayBuffer(width: size.width, height: size.height, data: byteMask) }
        mask.psdInverted = true
        mask.isEnabled = false

        func code(_ p: IntPoint) -> UInt16 { UInt16(14_011 + 17 * p.x + 13 * p.y) }
        let single = IntRect(x: 1, y: 5, width: 1, height: 1)
        var document: Document
        if mode == .cmyk {
            document = Document(size: size, inkFormat: .cmyk16, profile: try .generic())
            var inks = CMYKRaster(format: .cmyk16)
            inks.edit(bounds) { p, _ in CMYKSample(ink: SIMD4(repeating: code(p)), alpha: code(p)) }
            var dot = CMYKRaster(format: .cmyk16, at: single.origin)
            dot.edit(single) { _, _ in .black(.cmyk16) }
            document.layers = [Layer(name: "Bands", content: .inks(inks)),
                               Layer(name: "Dot", content: .inks(dot)),
                               Layer(name: "Empty", content: .inks(CMYKRaster(format: .cmyk16)))]
        } else {
            var raster = RasterContent(format: format)
            var dot = RasterContent(format: format, at: single.origin)
            if depth == .sixteen {
                raster.editExact16(in: bounds) { p, _ in SIMD4(repeating: code(p)) }
                dot.editExact16(in: single) { _, _ in SIMD4(repeating: 32768) }
            } else {
                let samples = (0..<size.height).flatMap { y in (0..<size.width).map { x in
                    let value = Float(code(IntPoint(x: x, y: y))) / 65535
                    return SIMD4(value / 2, value / 2, value / 2, value)
                } }
                samples.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: bounds) }
                [SIMD4<Float>(repeating: 0.5)].withUnsafeBufferPointer { dot.writeFloatPixels($0, stride: 1, in: single) }
            }
            let profile: WorkingColorProfile = mode == .grayscale && depth == .sixteen
                ? try .fileGray(nil, depth: depth) : .sRGB
            document = Document(size: size, workingProfile: profile, pixelFormat: format, layers: [
                Layer(name: "Bands", content: .pixels(raster)), Layer(name: "Dot", content: .pixels(dot)),
                Layer(name: "Empty", content: .pixels(RasterContent(format: format))),
            ])
            document.colorMode = mode
        }
        document.layers[0].mask = mask
        document.layers[1].isVisible = false

        try withIOTestDirectory { directory in
            let ext = large ? "psb" : "psd"
            let first = directory.appendingPathComponent("first.\(ext)")
            let second = directory.appendingPathComponent("second.\(ext)")
            for url in [first, second] { try DocumentIO.writePSD(document, flattened: PixelBuffer(size: size), to: url) }
            let data = try Data(contentsOf: first)
            #expect(try data == Data(contentsOf: second))
            let channels = try Self.firstLayerChannels(data, depth: depth.rawValue, large: large)
            #expect(channels[0]?.prefix(2) == Data([0, 3]))
            #expect(channels[-1]?.prefix(2) == Data([0, 3]))
            let maskChannel = try #require(channels[-2])
            try #require(maskChannel.prefix(2) == Data([0, 3]))
            let maskSamples = try decodePSDTestZIP(maskChannel.dropFirst(2), width: size.width, height: size.height,
                                                   depth: depth.rawValue, predicted: true)
            let expectedMask = depth == .sixteen ? Self.bigEndian(maskValues.map { ~$0 })
                : Self.bigEndian(byteMask.map { (Float(~$0) / 255).bitPattern })
            #expect(maskSamples == expectedMask)
            let reopened = try PSDReader.$bandBytes.withValue(1) { try DocumentIO.read(from: first) }
            #expect(reopened.colorMode == mode && reopened.bitDepth == depth)
            #expect(reopened.layers.map(\.name) == ["Bands", "Dot", "Empty"])
            let bands = try #require(reopened.layers.first)
            let restoredMask = try #require(bands.mask)
            #expect(restoredMask.origin == mask.origin && !restoredMask.isEnabled && restoredMask.defaultValue == 181)
            if depth == .sixteen {
                #expect(restoredMask.wordBuffer?.data == maskValues)
            } else {
                #expect(restoredMask.buffer.data == byteMask)
            }
            let points = [IntPoint.zero, IntPoint(x: 255, y: 255), IntPoint(x: 258, y: 260)]
            for point in points {
                if mode == .cmyk {
                    #expect(bands.inkRaster?.sample(at: point) ==
                            CMYKSample(ink: SIMD4(repeating: code(point)), alpha: code(point)))
                } else if mode == .lab {
                    let p = try #require(bands.raster?.exact16Pixel(at: point))
                    #expect(p.w == code(point))
                    #expect(abs(Int(p.x) - Int(code(point))) < 80)
                } else if depth == .sixteen {
                    #expect(bands.raster?.exact16Pixel(at: point) == SIMD4(repeating: code(point)))
                } else {
                    let a = Float(code(point)) / 65535
                    #expect(bands.raster?.pixel(atDocument: point) == SIMD4(a / 2, a / 2, a / 2, a))
                }
            }
            #expect(!reopened.layers[1].isVisible)
            if mode == .cmyk {
                #expect(reopened.layers[1].inkRaster?.sample(at: single.origin) == .black(.cmyk16))
                #expect(reopened.layers[2].inkRaster?.tiles.isEmpty == true)
            } else {
                #expect(reopened.layers[1].raster?.pixel(atDocument: single.origin).w ?? 0 > 0)
                #expect(reopened.layers[2].raster?.surface.tiles.isEmpty == true)
            }
        }
    }

    @Test(arguments: [16, 32], [false, true])
    func incompressibleChannelsUseLegacyCodec(depth: Int, raw: Bool) throws {
        let rowBytes = raw ? 66_004 : 12
        let height = raw ? 29 : 1
        var state: UInt64 = 574_321
        let bytes = Data((0..<(rowBytes * height)).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: state >> 56)
        })
        let fill: PSDChannelWriter.FillRow = { _, y, output in
            bytes.withUnsafeBytes { input in
                output.copyMemory(from: UnsafeRawBufferPointer(rebasing: input[(y * rowBytes)..<((y + 1) * rowBytes)]))
            }
        }
        let legacy = try FileIO.withScratch { file in
            let length = try PSDChannelWriter.write(to: file, rowBytes: rowBytes, rows: height, count: 1, large: false, fillRow: fill)
            try file.seek(toOffset: 0)
            return try FileIO.readExactly(length, from: file)
        }
        let actual = try FileIO.withScratch { file in
            let length = try PSDChannelWriter.writeLayer(to: file, rowBytes: rowBytes, rows: height, depth: depth,
                                                        large: false, fillRow: fill)
            #expect(try file.seekToEnd() == UInt64(length))
            try file.seek(toOffset: 0)
            return try FileIO.readExactly(length, from: file)
        }
        #expect(actual == legacy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_PSD_ZIP_MEMORY"] == "1"))
    func largeChannelFootprint() throws {
        // Run alone in a fresh release test process so the high-water mark belongs to this test.
        let width = 6000, height = 8192, rowBytes = width * 4
        let limit: UInt64 = 64 * 1024 * 1024
        func memory() throws -> task_vm_info_data_t {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            try #require(status == KERN_SUCCESS)
            return info
        }
        try FileIO.withScratch { file in
            let initial = try memory()
            let length = try PSDChannelWriter.writeLayer(to: file, rowBytes: rowBytes, rows: height, depth: 32, large: false) {
                _, y, output in
                let words = output.bindMemory(to: UInt32.self)
                for x in 0..<width { words[x] = Float((x + y) % 4096).bitPattern.bigEndian }
            }
            let written = try memory()
            #expect(UInt64(written.ledger_phys_footprint_peak) - initial.phys_footprint < limit)
            try file.seek(toOffset: 0)
            var input = try ByteReader(FileIO.readExactly(length, from: file))
            #expect(input.data.prefix(2) == Data([0, 3]))
            let rows = try PSDChannels.LayerRows(&input, rowBytes: rowBytes, rows: height, depth: 32, large: false)
            for first in stride(from: 0, to: height, by: Tile.size) {
                let band = try rows.decode(first..<(first + Tile.size), parallel: false)
                #expect(PSDChannels.sample(band, at: 0, depth: 32) == Float(first % 4096))
            }
            let read = try memory()
            #expect(UInt64(read.ledger_phys_footprint_peak) - initial.phys_footprint < limit)
            print("PSD ZIP \(rowBytes * height) expanded bytes, write peak \(UInt64(written.ledger_phys_footprint_peak) - initial.phys_footprint), write/read peak \(UInt64(read.ledger_phys_footprint_peak) - initial.phys_footprint)")
        }
    }

    /// Readers of 8-bit layers and of the merged image expect PackBits, whatever the layer channels use.
    @Test(arguments: [8, 16, 32], [false, true])
    func eightBitLayersAndMergedImagesUsePackBits(depth: Int, large: Bool) throws {
        let size = IntSize(width: 71, height: 43)
        var pixels = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width { pixels.setPixel(x, y, SIMD4(Float(x) / 71, Float(y) / 43, 0.25, 1)) }
        }
        let format = try #require(BitDepth(rawValue: depth)).pixelFormat
        let layer = Layer(name: "Pixels", content: .pixels(RasterContent(surface: TiledSurface(buffer: pixels, format: format))))
        let document = Document(size: size, pixelFormat: format, layers: [layer])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent(large ? "merged.psb" : "merged.psd")
            try DocumentIO.writePSD(document, flattened: pixels, to: url)
            let data = try Data(contentsOf: url)
            let channels = try Self.firstLayerChannels(data, depth: depth, large: large)
            #expect(Set(channels.keys) == [-1, 0, 1, 2])
            #expect(channels.values.allSatisfy { $0.prefix(2) == Data([0, depth == 8 ? 1 : 3]) })
            var reader = ByteReader(data)
            try reader.skip(26)
            try reader.skip(reader.u32())
            try reader.skip(reader.u32())
            try reader.skip(large ? reader.u64() : reader.u32())
            #expect(try reader.u16() == 1)
        }
    }

    private static func firstLayerChannels(_ data: Data, depth: Int, large: Bool) throws -> [Int: Data] {
        var file = ByteReader(data)
        try file.skip(26)
        try file.skip(file.u32())
        try file.skip(file.u32())
        var layerMask = try file.section(large ? file.u64() : file.u32())
        var records = try layerMask.section(large ? layerMask.u64() : layerMask.u32())
        if depth > 8 {
            try layerMask.skip(layerMask.u32())
            var block: ByteReader?
            while block == nil, let (key, content) = try PSDStructure.nextTaggedBlock(&layerMask, large: large, alignment: 4) {
                if key == "Lr\(depth)" { block = content }
            }
            records = try #require(block)
        }
        let count = abs(try records.i16())
        var first: [(Int, Int)] = []
        for index in 0..<count {
            try records.skip(16)
            let channels = try records.u16()
            for _ in 0..<channels {
                let id = try records.i16()
                let length = try large ? records.u64() : records.u32()
                if index == 0 { first.append((id, length)) }
            }
            try records.skip(12)
            try records.skip(records.u32())
        }
        var result: [Int: Data] = [:]
        for (id, length) in first { result[id] = try records.bytes(length) }
        return result
    }
}

/// Independent zlib decoder used by the PSD file-layout tests.
func decodePSDTestZIP(_ compressed: Data, width: Int, height: Int, depth: Int, predicted: Bool) throws -> Data {
    let rowBytes = width * (depth / 8)
    var bytes = [UInt8](repeating: 0, count: rowBytes * height)
    var length = UInt(bytes.count)
    let status = bytes.withUnsafeMutableBufferPointer { output in
        compressed.withUnsafeBytes { input in
            uncompress(output.baseAddress, &length, input.bindMemory(to: UInt8.self).baseAddress, UInt(compressed.count))
        }
    }
    guard status == Z_OK, length == bytes.count else { throw IOError.corrupt("test ZIP decode failed") }
    guard predicted else { return Data(bytes) }
    var result = Data()
    for row in 0..<height {
        let start = row * rowBytes
        if depth == 16 {
            var value: UInt16 = 0
            for position in stride(from: start, to: start + rowBytes, by: 2) {
                value &+= UInt16(bytes[position]) * 256 + UInt16(bytes[position + 1])
                result.append(UInt8(value / 256))
                result.append(UInt8(value % 256))
            }
        } else {
            for index in (start + 1)..<(start + rowBytes) { bytes[index] &+= bytes[index - 1] }
            for x in 0..<width {
                for byte in 0..<(depth / 8) { result.append(bytes[start + byte * width + x]) }
            }
        }
    }
    return result
}
