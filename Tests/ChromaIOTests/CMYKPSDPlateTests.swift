import ChromaCore
import ChromaIO
import Foundation
import ImageIO
import Testing

/// Deliberately independent of Chroma's PSD decoder. Reads classic PSD blocks, signed layer
/// channel IDs, the Lr16 alternate, big-endian samples and the document-wide PackBits row table.
@Suite struct CMYKPSDPlateTests {
    private enum Invalid: Error { case truncated, layout }
    private struct Bytes {
        var data: [UInt8]
        var i = 0

        mutating func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, n <= data.count - i else { throw Invalid.truncated }
            defer { i += n }
            return Array(data[i..<i+n])
        }
        mutating func number(_ n: Int) throws -> Int {
            try take(n).reduce(0) { $0 * 256 + Int($1) }
        }
        mutating func signed16() throws -> Int { Int(Int16(bitPattern: UInt16(try number(2)))) }
        mutating func block() throws -> Bytes { let n = try number(4); return Bytes(data: try take(n)) }
        mutating func samples(width: Int, planes: Int, bytes: Int) throws -> [[Int]] {
            let compression = try number(2)
            guard compression == 0 || compression == 1 else { throw Invalid.layout }
            var lengths: [Int] = []
            if compression == 1 { for _ in 0..<planes { lengths.append(try number(2)) } }
            var values = [[Int]]()
            for plane in 0..<planes {
                var decoded: [UInt8] = []
                if compression == 1 {
                    var row = Bytes(data: try take(lengths[plane]))
                    while row.i < row.data.count {
                        let code = try row.number(1)
                        if code < 128 { decoded += try row.take(code+1) }
                        else if code > 128 { decoded += Array(repeating: UInt8(try row.number(1)), count: 257-code) }
                    }
                } else { decoded = try take(width*bytes) }
                guard decoded.count == width*bytes else { throw Invalid.layout }
                var r = Bytes(data: decoded), out: [Int] = []
                for _ in 0..<width { out.append(try r.number(bytes)) }
                values.append(out)
            }
            return values
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func layerAndMergedChannels(format: CMYKFormat) throws {
        let m = format.maximum
        let samples = [CMYKSample(ink: SIMD4(1,17,m-1,m), alpha: 1),
                       CMYKSample(ink: SIMD4(0,m-1,m,17), alpha: m/2),
                       CMYKSample.black(format), CMYKSample(ink: SIMD4(m,0,1,m-1), alpha: 0)]
        var doc = Document(size: IntSize(width: 4, height: 1), inkFormat: format, profile: try .generic())
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(IntRect(x: 0,y: 0,width: 4,height: 1)) { p,_ in samples[p.x] } } }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.exportInks(doc, format: .psd, options: .init(), to: url)
        var file = try Bytes(data: Array(Data(contentsOf: url)))
        #expect(try file.take(4) == Array("8BPS".utf8))
        _ = try file.take(8)
        #expect(try file.number(2) == 5)
        #expect(try file.number(4) == 1)
        #expect(try file.number(4) == 4)
        #expect(try file.number(2) == format.depth.rawValue)
        #expect(try file.number(2) == 4)
        _ = try file.block()
        _ = try file.block()
        var section = try file.block(), layers = try section.block()
        if format == .cmyk16 {
            _ = try section.block()
            while section.i + 12 <= section.data.count {
                _ = try section.take(4)
                let tag = String(decoding: try section.take(4), as: UTF8.self)
                let block = try section.block()
                if tag == "Lr16" { layers = block; break }
                _ = try section.take((4-block.data.count%4)%4)
            }
        }
        #expect(try layers.signed16() == -1)
        #expect(try (0..<4).map { _ in try layers.number(4) } == [0, 0, 1, 4])
        var channels: [(Int, Int)] = []
        for _ in 0..<(try layers.number(2)) { channels.append((try layers.signed16(), try layers.number(4))) }
        #expect(Set(channels.map { $0.0 }) == Set([-1,0,1,2,3]))
        _ = try layers.take(12)
        _ = try layers.block()
        for (channel, length) in channels {
            var raw = Bytes(data: try layers.take(length))
            let values = try raw.samples(width: 4, planes: 1, bytes: format.sampleBytes)
            #expect(values[0] == samples.map { channel < 0 ? Int($0.alpha) : Int(m - $0.ink[channel]) })
        }
        let merged = try file.samples(width: 4, planes: 5, bytes: format.sampleBytes)
        for c in 0..<4 {
            let expected = samples.map { Int($0.alpha == 0 ? m : m - $0.ink[c]) }
            #expect(merged[c] == expected)
        }
        #expect(merged[4] == samples.map { Int($0.alpha) })
    }
}

extension CMYKPSDPlateTests {
    @Test func independentMergedOnlyCompressionFixtures() throws {
        // Four complemented process planes, no ICC, no layer resources. Encoded independently
        // with Python struct, PackBits literal runs and zlib, in raw/RLE/ZIP/prediction order.
        let fixtures = [
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAIAAQAAAAAAAAAAAAAAAAAAP/sAP7+9wABAdb/AAD/7v8=",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAIAAQAAAAAAAAAAAAAAAAAAQADAAMAAwADAAMAAwADAAMB/+wBAP4B/vcBAAEBAdYB/wABAP8B7v8=",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAIAAQAAAAAAAAAAAAAAAAAAnic+/+G4d+/7wyMjNf+MzD8f/cfAFL8CaI=",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAIAAQAAAAAAAAAAAAAAAAAA3ic+/+W4d+/nwyMjFf/MzL8fycIAFIxCLc=",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAQAAQAAAAAAAAAAAAAAAAAAP///+wAAP/+//7/9wAAAAEAAf/W//8AAAAA////7v//",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAQAAQAAAAAAAAAAAAAAAAAAQAFAAUABQAFAAUABQAFAAUD////7AMAAP/+A//+//cDAAAAAQMAAf/WA///AAADAAD//wP/7v//",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAQAAQAAAAAAAAAAAAAAAAAAnicDcaxEQAQAACxt/9+pnBanXBpglXud6rRMPkLmwdHuhOY",
            "OEJQUwABAAAAAAAAAAQAAAACAAAAAgAQAAQAAAAAAAAAAAAAAAAAA3icDcUxEQAwDMQwP4Twx1UY7Z4lbk6D1AvOaiDEozvqoz5FERGu"
        ]
        for (index, fixture) in fixtures.enumerated() {
            let file = try #require(Data(base64Encoded: fixture))
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
            defer { try? FileManager.default.removeItem(at: url) }
            try file.write(to: url)
            let doc = try DocumentIO.read(from: url)
            let fmt: CMYKFormat = index < 4 ? .cmyk8 : .cmyk16
            let m = fmt.maximum
            #expect(doc.inkFormat == fmt)
            #expect(doc.cmykProfile?.origin == .assumed)
            let r = try #require(doc.activeLayer?.inkRaster)
            let values: [SIMD4<UInt16>] = [SIMD4(0,1,m-1,m),SIMD4(19,8,41,0),SIMD4(m,m,0,17),SIMD4(1,m-1,m,0)]
            for i in values.indices {
                #expect(r.sample(at: IntPoint(x: i%2,y: i/2)) == CMYKSample(ink: values[i], alpha: m))
            }
            var extra = file
            extra[13] = 5
            try extra.write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
        }
    }
}

extension CMYKPSDPlateTests {
    @Test(arguments: CMYKFormat.allCases)
    func systemDecoderReadsTransparentMergedPSD(format: CMYKFormat) throws {
        let maxCode = format.maximum
        let half = (maxCode/2)+1
        let sample = CMYKSample(ink: SIMD4(0,maxCode,0,maxCode), alpha: half)
        let size = IntSize(width: 4,height: 1)
        let doc = Document(size: size, inkFormat: format, profile: try .generic(), background: sample)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.exportInks(doc, format: .psd, options: .init(), to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let storage = try #require(image.dataProvider?.data) as Data
        #expect(image.colorSpace?.model == .cmyk)
        #expect(image.alphaInfo == .last)
        #expect(image.bitsPerPixel == format.depth.rawValue * 5)
        let codes: [UInt16] = (0..<5).map { c in
            if format == .cmyk8 { return UInt16(storage[c]) }
            let v = storage.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2*c, as: UInt16.self) }
            return image.bitmapInfo.contains(.byteOrder16Little) ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
        }
        #expect(codes == [0,maxCode,0,maxCode,half])
    }
}

extension CMYKPSDPlateTests {
    @Test(arguments: CMYKFormat.allCases)
    func maskOverlayColorRecordsAreSkipped(format: CMYKFormat) throws {
        let m = format.maximum
        let samples = [CMYKSample(ink: SIMD4(1, 17, m - 1, m), alpha: m), CMYKSample(ink: SIMD4(0, m - 1, m, 17), alpha: m / 2),
                       CMYKSample.black(format), CMYKSample(ink: SIMD4(m, 0, 1, m - 1), alpha: 1)]
        let size = IntSize(width: 4, height: 1)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(IntRect(size: size)) { p, _ in samples[p.x] } } }
        var mask = LayerMask(size: size)
        mask.buffer.data = [41, 107, 173, 239]
        doc.layers[0].mask = mask
        try withIOTestDirectory { dir in
            let file = dir.appendingPathComponent("overlay.psd")
            try DocumentIO.exportInks(doc, format: .psd, options: .init(), to: file)
            let plain = try DocumentIO.read(from: file)
            try maskOverlayRecords(addedTo: Data(contentsOf: file)).write(to: file)
            let reopened = try DocumentIO.read(from: file)
            #expect(reopened.inkFormat == format && reopened.layers.count == plain.layers.count)
            let expected = try #require(plain.activeLayer?.inkRaster), raster = try #require(reopened.activeLayer?.inkRaster)
            for x in 0..<size.width {
                let point = IntPoint(x: x, y: 0)
                #expect(raster.sample(at: point) == expected.sample(at: point))
                #expect(raster.sample(at: point) == samples[x])
            }
            #expect(reopened.activeLayer?.mask?.buffer.data == mask.buffer.data)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func maskPrecision(format: CMYKFormat) throws {
        let size = IntSize(width: 4, height: 1)
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        var mask = LayerMask(size: size)
        mask.buffer.data = [41, 107, 173, 239]
        doc.layers[0].mask = mask
        try withIOTestDirectory { dir in
            let file = dir.appendingPathComponent("mask.psd")
            try DocumentIO.exportInks(doc, format: .psd, options: .init(), to: file)
            let reopened = try DocumentIO.read(from: file)
            #expect(reopened.activeLayer?.mask?.buffer.data == mask.buffer.data)
            guard format == .cmyk16 else { return }
            // These four 16-bit mask samples form one PackBits literal. Change only the low
            // byte of the second sample in every layer section, retaining valid channel framing.
            var psd = try Data(contentsOf: file)
            let row = Data(mask.buffer.data.flatMap { [$0, $0] })
            var changes = 0
            while let range = psd.range(of: row) {
                psd[range.lowerBound + 3] -= 1
                changes += 1
            }
            #expect(changes > 0)
            try psd.write(to: file)
            let wordMask = try #require(DocumentIO.read(from: file).activeLayer?.mask?.wordBuffer)
            #expect(wordMask.data == [10537, 27498, 44461, 61423])
        }
    }
}
