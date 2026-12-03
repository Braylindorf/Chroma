import ChromaCore
import ChromaIO
import Foundation
import Testing

@Suite struct CMYKRoundTripTests {
    @Test(arguments: CMYKFormat.allCases)
    func nativeRoundTrip(format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        var document = Document(size: IntSize(width: 258, height: 2), inkFormat: format, profile: profile)
        let maximum = format.maximum
        let values = [CMYKSample.black(format), CMYKSample.paper(format),
                      CMYKSample(ink: SIMD4(1, maximum-1, maximum, 0), alpha: 1),
                      CMYKSample(ink: SIMD4(maximum-1, maximum, 1, 0), alpha: 0)]
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { layer in
            layer.withInks { raster in
                raster.offset = IntPoint(x: -1, y: 0)
                raster.edit(IntRect(x: 253, y: 0, width: 4, height: 1)) { p, _ in values[p.x-253] }
            }
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(document, to: url)
        let loaded = try DocumentIO.read(from: url)
        #expect(loaded.inkFormat == format)
        #expect(loaded.cmykProfile == profile)
        let raster = try #require(loaded.layer(id)?.inkRaster)
        #expect(raster.offset == IntPoint(x: -1, y: 0))
        for i in values.indices { #expect(raster.sample(at: IntPoint(x: 253+i, y: 0)) == values[i]) }
    }

    @Test(arguments: CMYKFormat.allCases)
    func tiffStrips(format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        let size = IntSize(width: 3, height: 1)
        var doc = Document(size: size, inkFormat: format, profile: profile)
        let m = format.maximum
        let samples = [CMYKSample(ink: SIMD4(0,1,m-1,m), alpha: 1), .black(format), .paper(format)]
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(IntRect(size: size)) { p, _ in samples[p.x] } } }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".tif")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.tiffCompression = .none
        try DocumentIO.export(document: doc, flattened: PixelBuffer(size: size), format: .tiff, options: options, to: url)
        let data = try Data(contentsOf: url)
        let little = data.starts(with: [0x49, 0x49])
        func number(_ offset: Int, _ bytes: Int) -> Int {
            (0..<bytes).reduce(0) { $0 | Int(data[offset+$1]) << (8*(little ? $1 : bytes-1-$1)) }
        }
        let directory = number(4,4)
        var fields: [Int: Int] = [:]
        for i in 0..<number(directory,2) {
            let entry = directory+2+12*i
            fields[number(entry,2)] = entry
        }
        func scalar(_ tag: Int) throws -> Int {
            let entry = try #require(fields[tag])
            return number(entry+8, number(entry+2,2) == 3 ? 2 : 4)
        }
        #expect(try scalar(262) == 5)
        #expect(try scalar(259) == 1)
        #expect(try scalar(277) == 5)
        #expect(try scalar(338) == 2)
        let icc = try #require(fields[34675]), start = number(icc+8,4)
        #expect(data[start..<start+number(icc+4,4)] == profile.bytes)
        var offset = try scalar(273)
        for sample in samples {
            for value in [sample.ink.x,sample.ink.y,sample.ink.z,sample.ink.w,sample.alpha] {
                #expect(number(offset,format.sampleBytes) == Int(value))
                offset += format.sampleBytes
            }
        }
        let result = try DocumentIO.read(from: url)
        let raster = try #require(result.activeLayer?.inkRaster)
        #expect(result.cmykProfile?.bytes == profile.bytes)
        for x in samples.indices { #expect(raster.sample(at: IntPoint(x: x, y: 0)) == samples[x]) }
    }
}

extension CMYKRoundTripTests {
    /// A classic, uncompressed separated TIFF assembled directly from directory fields.
    private func separatedTIFF(format: CMYKFormat, little: Bool, extra: Int) -> Data {
        func encode(_ value: Int, _ width: Int) -> [UInt8] {
            (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * (little ? $0 : width - 1 - $0))) }
        }
        let tags = [256, 257, 258, 259, 262, 273, 274, 277, 278, 279, 284, 332, 338]
        let bitsOffset = 8 + 2 + tags.count * 12 + 4
        let strip = bitsOffset + 10
        let size = format.sampleBytes * 10
        let values = [2, 1, bitsOffset, 1, 5, strip, 6, 5, 1, size, 1, 1, extra]
        var bytes = little ? [UInt8](repeating: 73, count: 2) : [UInt8](repeating: 77, count: 2)
        bytes += encode(42, 2) + encode(8, 4) + encode(tags.count, 2)
        for (tag, value) in zip(tags, values) {
            let long = tag == 273 || tag == 279
            bytes += encode(tag, 2) + encode(long ? 4 : 3, 2) + encode(tag == 258 ? 5 : 1, 4)
            bytes += tag == 258 || long ? encode(value, 4) : encode(value, 2) + [0, 0]
        }
        bytes += encode(0, 4)
        for _ in 0..<5 { bytes += encode(format.depth.rawValue, 2) }
        let m = Int(format.maximum), a = m / 3
        let recipe = extra == 1 ? [a, 0, a, a, a] : [m, 23, m-1, m, a]
        for value in recipe + [0, m, 0, 1, m] { bytes += encode(value, format.sampleBytes) }
        return Data(bytes)
    }

    @Test(arguments: CMYKFormat.allCases, [false, true])
    func orientedTIFFAndAlpha(format: CMYKFormat, little: Bool) throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("oriented.tif")
            let m = format.maximum
            for extra in [2, 1, 0] {
                try separatedTIFF(format: format, little: little, extra: extra).write(to: url)
                if extra == 0 {
                    #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
                    continue
                }
                let doc = try DocumentIO.read(from: url)
                let raster = try #require(doc.activeLayer?.inkRaster)
                #expect(doc.size == IntSize(width: 1, height: 2))
                #expect(doc.cmykProfile?.origin == .assumed)
                let ink: SIMD4<UInt16> = extra == 1 ? SIMD4(m, 0, m, m) : SIMD4(m, 23, m-1, m)
                #expect(raster.sample(at: .zero) == CMYKSample(ink: ink, alpha: m/3))
                #expect(raster.sample(at: IntPoint(x: 0, y: 1)) == CMYKSample(ink: SIMD4(0, m, 0, 1), alpha: m))
            }
        }
    }
}

extension CMYKRoundTripTests {
    @Test(arguments: [ColorMode.rgb, .cmyk], CMYKFormat.allCases)
    func emptyRasterPlacementUsesSameSafetyRangeAsPopulatedTiles(mode: ColorMode, format: CMYKFormat) throws {
        let size = IntSize(width: 2, height: 2)
        var doc = mode == .cmyk ? Document(size: size, inkFormat: format, profile: try .generic()) :
            Document(size: size, pixelFormat: format == .cmyk8 ? .rgba8 : .rgba16f, background: nil)
        let id = try #require(doc.activeLayerID)
        let invalidOffset = IntPoint(x: Int.max/4 + 1, y: 0)
        doc.updateLayer(id) { layer in
            if mode == .cmyk { layer.withInks { $0.offset = invalidOffset } }
            else { layer.withPixels { $0.offset = invalidOffset } }
        }
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("placement.chroma")
            try DocumentIO.writeNative(doc, to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
        }
    }
}
