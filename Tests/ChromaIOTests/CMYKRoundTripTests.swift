import ChromaCore
@testable import ChromaIO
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
    func opaqueTIFFStillNeedsAnAlphaPlane(format: CMYKFormat) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("opaque.tiff")
            try TIFFStripWriter.write(size: IntSize(width: 1, height: 1), colors: 4, alpha: false,
                                      depth: format.depth.rawValue, photometric: 5, profile: nil,
                                      resolution: 72, compression: .none, to: url) { emit in
                try emit(Data(count: 4 * format.sampleBytes), true)
            }
            let opened = try RasterIO.$maximumRasterBytes.withValue(format.byteCount) { try RasterIO.read(url) }
            #expect(opened.inkFormat == format)
            try RasterIO.$maximumRasterBytes.withValue(format.byteCount - 1) {
                do {
                    _ = try RasterIO.read(url)
                    Issue.record("Opened a CMYK tile without room for its alpha plane")
                } catch IOError.tooLarge {}
            }
        }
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
        let valid = doc
        let invalidOffset = IntPoint(x: Int.max/4 + 1, y: 0)
        doc.updateLayer(id) { layer in
            if mode == .cmyk { layer.withInks { $0.offset = invalidOffset } }
            else { layer.withPixels { $0.offset = invalidOffset } }
        }
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("placement.chroma")
            try DocumentIO.writeNative(valid, to: url)
            let previous = try Data(contentsOf: url)
            #expect(throws: IOError.self) { try DocumentIO.writeNative(doc, to: url) }
            #expect(try Data(contentsOf: url) == previous)
        }
        // Corrupt a valid manifest independently of the writer's placement check.
        do {
            _ = try NativeDamageTests().reading(from: valid) { manifest in
                let kind = mode == .cmyk ? "inks" : "pixels"
                var layers = try #require(manifest["layers"] as? [[String: Any]])
                var content = try #require(layers[0]["content"] as? [String: [String: [String: Any]]])
                try #require(content[kind]?["_0"]?["offset"] != nil)
                content[kind]?["_0"]?["offset"] = ["x": invalidOffset.x, "y": 0]
                layers[0]["content"] = content
                manifest["layers"] = layers
            }
            Issue.record("Read a raster with an invalid offset")
        } catch IOError.corrupt(let reason) {
            #expect(reason.contains("raster offset"))
        }
    }
}

extension CMYKRoundTripTests {
    @Test(arguments: CMYKFormat.allCases)
    func clippedLayersAndMergedExports(format: CMYKFormat) throws {
        try withIOTestDirectory { directory in
            let m = format.maximum
            let size = IntSize(width: 33, height: 1)
            var doc = Document(size: size, inkFormat: format, profile: try .generic())
            func layer(_ name: String, _ sample: (IntPoint) -> CMYKSample) -> Layer {
                var raster = CMYKRaster(format: format)
                raster.edit(doc.bounds) { p, _ in sample(p) }
                return Layer(name: name, content: .inks(raster))
            }
            var seed: UInt64 = 57
            func code() -> UInt16 {
                seed = seed &* 6364136223846793005 &+ 1
                return UInt16(truncatingIfNeeded: seed >> 32) & m
            }
            let base = layer("Base") { p in
                CMYKSample(ink: SIMD4(code(), code(), code(), code()),
                           alpha: p.x == 32 ? 0 : UInt16(p.x + 1) * (m / 33))
            }
            var clip = layer("Clip") { p in
                CMYKSample(ink: SIMD4(code(), code(), code(), code()),
                           alpha: UInt16(33 - p.x) * (m / 33))
            }
            clip.isClippingMask = true
            var group = Layer.group("Clipped group", children: [clip])
            group.isClippingMask = true
            doc.layers = [base, group]
            for ext in ["chroma", "psd", "psb", "tiff"] {
                let url = directory.appending(path: "Clipping.\(ext)")
                var options = ExportOptions()
                options.sixteenBit = format == .cmyk16
                switch ext {
                case "chroma": try DocumentIO.writeNative(doc, to: url)
                case "tiff": try DocumentIO.exportInks(doc, format: .tiff, options: options, to: url)
                default: try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: size), options: options, to: url)
                }
                let read = try DocumentIO.read(from: url)
                if ext != "tiff" {
                    #expect(read.layers.map(\.isClippingMask) == [false, true])
                    #expect(read.layers.last?.children?.first?.isClippingMask == true)
                }
                for x in 0..<size.width {
                    let p = IntPoint(x: x, y: 0)
                    let b = try #require(base.inkRaster?.sample(at: p))
                    let c = try #require(clip.inkRaster?.sample(at: p))
                    let mix = Double(c.alpha) / Double(m)
                    let expected = SIMD4<Double>(b.ink) * (1 - mix) + SIMD4<Double>(c.ink) * mix
                    let actual = read.mergedInks(at: p).quantized(to: format)
                    #expect(actual.alpha == b.alpha, "\(ext) at \(x)")
                    for i in 0..<4 {
                        let expectedCode = b.alpha > 0 ? Int(expected[i].rounded()) : 0
                        #expect(abs(Int(actual.ink[i]) - expectedCode) <= 1, "\(ext) at \(x)")
                    }
                }
            }
        }
    }
}

extension CMYKRoundTripTests {
    @Test(arguments: CMYKFormat.allCases)
    func jpegMattesClipsWithinTheBase(format: CMYKFormat) throws {
        try withIOTestDirectory { directory in
            var doc = Document(size: IntSize(width: 32, height: 16), inkFormat: format, profile: try .generic())
            let m = format.maximum
            var base = CMYKRaster(format: format)
            base.fill(IntRect(x: 0, y: 0, width: 16, height: 16), with: CMYKSample(ink: [m, 0, 0, 0], alpha: m / 3))
            var clip = CMYKRaster(format: format)
            clip.fill(doc.bounds, with: CMYKSample(ink: [0, m, 0, 0], alpha: m / 3))
            var top = Layer(name: "Clip", content: .inks(clip))
            top.isClippingMask = true
            doc.layers = [Layer(name: "Base", content: .inks(base)), top]
            let url = directory.appending(path: "Clipping.jpg")
            var options = ExportOptions()
            options.quality = 1
            try DocumentIO.exportInks(doc, format: .jpeg, options: options, to: url)
            let decoded = try DocumentIO.read(from: url)
            let raster = try #require(decoded.activeLayer?.inkRaster)
            // The base has one-third coverage. The clip replaces one-third of cyan with magenta.
            let expected = SIMD4<Double>(2, 1, 0, 0) * (255.0 / 9)
            let pixel = raster.sample(at: IntPoint(x: 4, y: 4))
            #expect(pixel.alpha == 255)
            for i in 0..<4 { #expect(abs(Double(pixel.ink[i]) - expected[i]) <= 2) }
            #expect(raster.sample(at: IntPoint(x: 28, y: 4)) == .paper(.cmyk8))
        }
    }
}
