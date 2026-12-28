@testable import ChromaIO
import ChromaCore
import Foundation
import ImageIO
import PrismColorCore
import Testing
import zlib

@Suite struct RasterColorTagTests {
    @Test func codedHDRCountsWholeFloatTiles() throws {
        let data = try png(16, 2, Array(repeating: 255, count: 12), tags: [("cICP", Data([9, 16, 0, 1]))])
        let budget = Tile.size * Tile.size * 8
        try RasterIO.$maximumRasterBytes.withValue(budget) {
            let doc = try RasterIO.readTransferImage(data)
            #expect(doc.pixelFormat == .rgba32f)
            let pixel = try #require(doc.activeLayer?.raster).pixel(atDocument: .zero)
            #expect(abs(pixel.x - 10000 / 203) < 0.0001)
        }
        RasterIO.$maximumRasterBytes.withValue(budget - 1) {
            #expect(throws: IOError.self) { try RasterIO.readTransferImage(data) }
        }
    }

    private let p3: [UInt8] = [12, 13, 0, 1]

    @Test(arguments: [8, 16], [2, 6])
    func pngCodedColorKeepsDeviceSamples(_ depth: Int, _ layout: Int) throws {
        let codes: [UInt8] = switch (layout, depth) {
        case (2, 8): [17, 137, 239, 200, 70, 50]
        case (6, 8): [17, 137, 239, 0, 200, 70, 50, 53]
        case (2, _): [17, 1, 137, 2, 239, 3, 200, 4, 70, 5, 50, 6]
        default: [17, 1, 137, 2, 239, 3, 0, 0, 200, 4, 70, 5, 50, 6, 53, 7]
        }
        let data = try png(depth, layout, codes, tags: [("cICP", Data(p3))])
        let doc = try open(data)
        #expect(doc.colorProfile == .system(.displayP3, origin: .embedded))
        if depth == 16 {
            let exact = try #require(try Exact16PNG.read(data))
            let alpha: UInt16 = layout == 6 ? 0x3507 : .max
            for image in [doc, exact] {
                let raster = try #require(image.activeLayer?.raster)
                #expect(raster.exact16Pixel(at: .zero) == SIMD4(0x1101, 0x8902, 0xef03, layout == 6 ? 0 : .max))
                #expect(raster.exact16Pixel(at: IntPoint(x: 1, y: 0)) == SIMD4(0xc804, 0x4605, 0x3206, alpha))
            }
        } else {
            #expect(try pixel(doc, 0) == [17, 137, 239, layout == 6 ? 0 : 255])
            #expect(try pixel(doc, 1) == [200, 70, 50, layout == 6 ? 53 : 255])
        }
    }

    @Test(arguments: [false, true])
    func pngIndexedColorKeepsPaletteSamples(_ transparent: Bool) throws {
        var tags = [("cICP", Data(p3)), ("PLTE", Data([17, 137, 239, 200, 70, 50]))]
        if transparent { tags.append(("tRNS", Data([0, 53]))) }
        let doc = try open(png(2, 3, [0x10], tags: tags))
        #expect(doc.colorProfile == .system(.displayP3, origin: .embedded))
        #expect(try pixel(doc, 0) == [17, 137, 239, transparent ? 0 : 255])
        #expect(try pixel(doc, 1) == [200, 70, 50, transparent ? 53 : 255])
    }

    @Test(arguments: [8, 16])
    func pngGrayGamma(_ depth: Int) throws {
        let data = try png(depth, 0, depth == 8 ? [17, 137] : [17, 1, 137, 2],
                           tags: [("gAMA", numbers(50000))])
        let doc = try open(data)
        #expect(doc.colorMode == .grayscale)
        #expect(doc.colorProfile.origin == .embedded)
        let curve = try #require(doc.colorProfile.icc.toneCurves["kTRC"])
        switch curve {
        case .gamma(let power): #expect(power == 2)
        case .parametric(let p): #expect(p.type == 0 && p.parameters == [2])
        default: Issue.record("Expected a power curve of 2")
        }
        if depth == 8 {
            #expect(try pixel(doc, 1) == [137, 137, 137, 255])
        } else {
            let exact = try #require(try Exact16PNG.read(data))
            #expect(exact.activeLayer?.raster?.exact16Pixel(at: .zero) == SIMD4(0x1101, 0x1101, 0x1101, .max))
        }
    }

    @Test(arguments: [8, 16])
    func pngColorChunkPrecedence(_ depth: Int) throws {
        let codes: [UInt8] = depth == 8 ? [17, 137, 239, 200, 70, 50] : [17, 1, 137, 2, 239, 3, 200, 4, 70, 5, 50, 6]
        let profile = WorkingColorProfile.adobeRGB
        let icc = Data("Profile\0\0".utf8) + (try compress(profile.bytes))
        let gamma = ("gAMA", numbers(50000))
        let sRGB = ("sRGB", Data([0]))
        let tags = [gamma, sRGB, ("iCCP", icc), ("cICP", Data(p3))]
        for reversed in [false, true] {
            for count in 2...4 {
                let selected = Array(tags.prefix(count))
                let data = try png(depth, 2, codes, tags: reversed ? Array(selected.reversed()) : selected)
                let doc = try open(data)
                let expected: WorkingColorProfile = switch count {
                case 2: .system(.sRGB, origin: .embedded)
                case 3: .system(.adobeRGB, origin: .embedded)
                default: .system(.displayP3, origin: .embedded)
                }
                #expect(doc.colorProfile == expected)
                if depth == 8 {
                    #expect(try pixel(doc, 0) == [17, 137, 239, 255])
                } else {
                    #expect(doc.activeLayer?.raster?.exact16Pixel(at: .zero) == SIMD4(0x1101, 0x8902, 0xef03, .max))
                }
            }
        }
        let unspecified = ("cICP", Data([12, 2, 0, 1]))
        let doc = try open(png(depth, 2, codes, tags: Array(tags.prefix(3)) + [unspecified]))
        #expect(doc.colorProfile == .system(.adobeRGB, origin: .embedded))
    }

    @Test func heicReadsPrimaryNCLX() throws {
        try checkCodedHEIF("heic")
    }

    @Test(.enabled(if: (CGImageSourceCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "This macOS ImageIO does not advertise AVIF decoding"))
    func avifReadsPrimaryNCLX() throws {
        try checkCodedHEIF("avif")
    }

    private func checkCodedHEIF(_ suffix: String) throws {
        let url = try #require(Bundle.module.url(forResource: "CodedDisplayP3", withExtension: suffix, subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: url)
        #expect(try RasterICC.read(bytes, container: .heif) == nil)
        let doc = try DocumentIO.read(from: url)
        #expect(doc.colorProfile == .system(.displayP3, origin: .embedded))
        // The system decoder may round a code one step either way.
        let codes = try pixel(doc, 0)
        #expect(zip(codes, [18, 137, 238] as [UInt8]).allSatisfy { abs(Int($0) - Int($1)) <= 1 } && codes[3] == 255, "\(codes)")
    }

    @Test(arguments: [ExportFormat.png, .heic])
    func reconstructedProfileExportsAsICC(_ format: ExportFormat) throws {
        let original = try open(png(8, 2, [17, 137, 239, 200, 70, 50], tags: [("cICP", Data(p3))]))
        let profile = WorkingColorProfile.displayP3
        let raster = try #require(original.activeLayer?.raster)
        let flat = raster.read(documentRect: original.bounds)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("export.\(format.fileExtension)")
            try DocumentIO.export(document: original, flattened: flat, format: format, options: ExportOptions(), to: url)
            let bytes = try Data(contentsOf: url)
            #expect(try RasterICC.read(bytes, container: format == .png ? .png : .heif) == profile.bytes)
            #expect(try DocumentIO.read(from: url).colorProfile.bytes == profile.bytes)
        }
    }

    @Test func pngExportRemovesCompetingTags() throws {
        let codes: [UInt8] = [17, 137, 239, 200, 70, 50]
        let data = try png(8, 2, codes, tags: [("cICP", Data(p3)), ("sRGB", Data([0])), ("gAMA", numbers(50000))])
        let tagged = try RasterICCExport.exact(WorkingColorProfile.adobeRGB.bytes, in: data, container: .png)
        let restored = try open(tagged)
        #expect(restored.colorProfile == .system(.adobeRGB, origin: .embedded))
        #expect(try pixel(restored, 0) == [17, 137, 239, 255])
        let untagged = try RasterICCExport.exact(nil, in: tagged, container: .png)
        let assumed = try open(untagged)
        #expect(assumed.colorProfile == .system(.sRGB, origin: .assumed))
        #expect(try pixel(assumed, 0) == [17, 137, 239, 255])
    }

    @Test func narrowRangePNGFallsThroughToTheNextColorChunk() throws {
        let narrow = ("cICP", Data([1, 1, 0, 0]))
        let icc = Data("Profile\0\0".utf8) + (try compress(WorkingColorProfile.adobeRGB.bytes))
        let codes: [UInt8] = [17, 137, 239, 200, 70, 50]
        let cases: [([(String, Data)], WorkingColorProfile)] = [
            ([narrow], .system(.sRGB, origin: .assumed)),
            ([narrow, ("sRGB", Data([0]))], .system(.sRGB, origin: .embedded)),
            ([narrow, ("iCCP", icc)], .system(.adobeRGB, origin: .embedded))
        ]
        for (tags, expected) in cases {
            let doc = try open(png(8, 2, codes, tags: tags))
            #expect(doc.colorProfile == expected)
            #expect(try pixel(doc, 0) == [17, 137, 239, 255])
        }
        let gamma = try open(png(8, 2, codes, tags: [narrow, ("gAMA", numbers(50000))]))
        #expect(gamma.colorProfile.origin == .embedded)
        let p = try ParametricCurve(type: 0, parameters: [2])
        #expect(gamma.colorProfile.icc.toneCurves["rTRC"] == .parametric(p))
    }

    @Test(arguments: [UInt8(16), 18], [false, true])
    func pngHDRLinearizesUnmodified16BitSamples(_ transfer: UInt8, _ gray: Bool) throws {
        let reference: UInt16 = transfer == 16 ? 38056 : 49151
        let alpha: UInt16 = 32768
        let samples: [UInt16] = gray
            ? [reference, .max, .max, alpha]
            : [reference, reference, reference, .max, reference, .max, 0, alpha]
        let codes = samples.flatMap { [$0 >> 8, $0 & 0xff].map(UInt8.init) }
        let data = try png(16, gray ? 4 : 6, codes, tags: [("cICP", Data([9, transfer, 0, 1]))])
        let pixels = try checkHDROpenAndPlace(data, extension: "png")
        let peak: Float = transfer == 16 ? 10000 : 1000
        let a = Float(alpha) / 65535
        #expect(abs(pixels[0].x - (transfer == 16 ? 1.0000809 : 1.0007262)) < 0.00010)
        #expect(pixels[0].x == pixels[0].y && pixels[0].y == pixels[0].z)
        #expect(pixels[0].w == 1 && pixels[1].w == a)
        if gray || transfer == 16 {
            #expect(abs(pixels[1].y - peak / 203 * a) < 0.0001)
        } else {
            // BT.2100 OOTF with luminance from all three inverse-OETF channels.
            #expect(abs(pixels[1].x - 0.6157307) < 0.0001)
            #expect(abs(pixels[1].y - 2.3238856) < 0.0001)
        }
        #expect(pixels[1].z == (gray ? pixels[1].y : 0))
    }

    @Test(arguments: [UInt8(16), 18])
    func heicHDRKeepsPackedTenBitSamples(_ transfer: UInt8) throws {
        let url = try #require(Bundle.module.url(forResource: "CodedPQ10", withExtension: "heic", subdirectory: "Fixtures"))
        var data = try Data(contentsOf: url)
        let tag = try #require(data.range(of: Data("nclx".utf8)))
        data[tag.upperBound + 3] = transfer
        #expect(try RasterICC.read(data, container: .heif) == nil)
        let pixels = try checkHDROpenAndPlace(data, extension: "heic")
        // The original encoded neutral patches, rounded to 10-bit, are 594 and 937.
        #expect(abs(pixels[0].x - (transfer == 16 ? 0.9995818 : 0.3764107)) < 0.00010)
        #expect(abs(pixels[32].x - (transfer == 16 ? 22.310325 : 2.850264)) < 0.00010)
    }

    @Test func heifProviderRetriesMissingDataOnce() throws {
        let samples = Data([1, 2, 3, 4])
        for failures in 0...2 {
            var calls = 0
            func copy() -> CFData? {
                calls += 1
                return calls <= failures ? nil : samples as CFData
            }
            if failures == 2 {
                #expect(throws: IOError.self) { try CodedHDRRaster.heifSamples(copy) }
            } else {
                #expect(try CodedHDRRaster.heifSamples(copy) as Data == samples)
            }
            #expect(calls == min(failures + 1, 2))
        }
    }

    @Test func concurrentHEICReadsKeepHDRHighlights() throws {
        let url = try #require(Bundle.module.url(forResource: "CodedPQ10", withExtension: "heic", subdirectory: "Fixtures"))
        let pq = try Data(contentsOf: url)
        var hlg = pq
        let tag = try #require(pq.range(of: Data("nclx".utf8)))
        hlg[tag.upperBound + 3] = 18
        try withIOTestDirectory { directory in
            let hlgURL = directory.appendingPathComponent("HLG.heic")
            try hlg.write(to: hlgURL)
            let inputs: [(URL, Data, Float)] = [(url, pq, 22.310325), (hlgURL, hlg, 2.850264)]
            DispatchQueue.concurrentPerform(iterations: 8) { lane in
                do {
                    for i in 0..<8 {
                        let (file, data, expected) = inputs[(lane + i) % 2]
                        let opened = try DocumentIO.read(from: file)
                        let placed = try DocumentIO.readForPlacement(from: file, into: opened, settings: .init())
                        for doc in [opened, placed] {
                            let raster = try #require(doc.activeLayer?.raster)
                            let highlight = raster.readFloatPixels(in: doc.bounds)[32].x
                            try #require(doc.bitDepth == .thirtyTwo && doc.colorProfile.origin == .embedded)
                            try #require(abs(highlight - expected) < 0.0001)
                        }
                        let clipboard = try #require(DocumentIO.decodeImage(data: data, workingProfile: opened.colorProfile))
                        try #require(clipboard.pixel(32, 0).x == Float(Float16(expected)))
                    }
                } catch {
                    if !(error is ExpectationFailedError) { Issue.record(error) }
                }
            }
        }
    }

    @Test(.enabled(if: (CGImageSourceCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "This macOS ImageIO does not advertise AVIF decoding"))
    func avifPQKeepsUnmatchedRGBSamples() throws {
        let url = try #require(Bundle.module.url(forResource: "CodedDisplayP3", withExtension: "avif", subdirectory: "Fixtures"))
        var data = try Data(contentsOf: url)
        let tag = try #require(data.range(of: Data("nclx".utf8)))
        data[tag.upperBound + 1] = 9
        data[tag.upperBound + 3] = 16
        let pixels = try checkHDROpenAndPlace(data, extension: "avif")
        // The unchanged nonlinear decoder codes are R=18, G=137, B=238. The system decoder may round one a step either
        // way, and each value must still be exactly what its code stands for.
        for (value, code) in [(pixels[0].x, 18), (pixels[0].y, 137), (pixels[0].z, 238)] {
            let near = (code - 1...code + 1).map(linearPQ)
            #expect(near.contains { abs(Double(value) - $0) < $0 * 0.0001 }, "\(value) for code \(code), not one of \(near)")
        }
    }

    /// The linear value of an 8-bit PQ code (SMPTE ST 2084), where 1 is 203 nits.
    private func linearPQ(_ code: Int) -> Double {
        let e = pow(Double(code) / 255, 32.0 / 2523)
        return 10000 / 203 * pow(max(e - 3424.0 / 4096, 0) / (2413.0 / 128 - 2392.0 / 128 * e), 16384.0 / 2610)
    }

    private func checkHDROpenAndPlace(_ data: Data, extension suffix: String) throws -> [SIMD4<Float>] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(suffix)")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let opened = try DocumentIO.read(from: url)
        let placed = try DocumentIO.readForPlacement(from: url, into: opened, settings: .init())
        #expect(opened.bitDepth == .thirtyTwo && opened.colorMode == .rgb)
        #expect(opened.colorProfile.origin == .embedded)
        #expect(opened.colorProfile.toneGamma == 1)
        let red = try #require(opened.colorProfile.icc.colorants["rXYZ"])
        #expect(abs(red.x - 0.67351545) < 0.00007)
        #expect(abs(red.y - 0.27905902) < 0.00007)
        #expect(placed.colorProfile == opened.colorProfile)
        let pixels = try #require(opened.activeLayer?.raster).readFloatPixels(in: opened.bounds)
        let placedPixels = try #require(placed.activeLayer?.raster).readFloatPixels(in: placed.bounds)
        #expect(pixels == placedPixels)
        let clipboard = try #require(DocumentIO.decodeImage(data: data, workingProfile: opened.colorProfile))
        #expect(clipboard.pixel(0, 0) == SIMD4<Float>(SIMD4<Float16>(pixels[0])))
        return pixels
    }

    @Test func pngUnusableColorTagsFallBack() throws {
        let invalid: [[(String, Data)]] = [
            [],
            [("cICP", Data([9, 13, 0]))],
            [("cICP", Data([9, 13, 0, 9]))],
            [("cICP", Data([9, 13, 1, 1]))],
            [("cICP", Data([2, 13, 0, 1]))],
            [("cICP", Data([9, 2, 0, 1]))],
            [("cICP", Data([109, 13, 0, 1]))],
            [("sRGB", Data([4]))],
            [("gAMA", Data([1, 2, 3]))],
            [("gAMA", numbers(0))],
            [("gAMA", numbers(UInt32.max))],
            [("gAMA", numbers(1))],
            [("cHRM", numbers(31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000))],
            [("gAMA", numbers(50000)), ("cHRM", numbers(31270, 32900, 64000, 33000, 64000, 33000, 15000, 6000))],
            [("gAMA", numbers(50000)), ("cHRM", numbers(UInt32.max, 32900, 64000, 33000, 30000, 60000, 15000, 6000))]
        ]
        for tags in invalid {
            let doc = try open(png(8, 2, [17, 137, 239, 200, 70, 50], tags: tags))
            #expect(doc.colorProfile == .system(.sRGB, origin: .assumed), "Chunks: \(tags)")
            #expect(try pixel(doc, 0) == [17, 137, 239, 255])
        }
    }

    @Test func pngSDRProfilesReproduceReferenceColors() throws {
        let gamma = ("gAMA", numbers(50000))
        let p3Primaries = ("cHRM", numbers(31270, 32900, 68000, 32000, 26500, 69000, 15000, 6000))
        let standardGamma = ("gAMA", numbers(45455))
        let standardPrimaries = ("cHRM", numbers(31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000))
        // Expected values apply the published transfer and D65 primary matrices, then encode IEC sRGB.
        let cases: [([(String, Data)], SIMD3<Double>)] = [
            ([("cICP", Data([1, 13, 0, 1]))], [0.43529412, 0.53725490, 0.66666667]),
            ([("cICP", Data(p3))], [0.40786438, 0.54102170, 0.67901860]),
            ([("cICP", Data([1, 1, 0, 1]))], [0.48604880, 0.58101684, 0.69995493]),
            ([("cICP", Data([9, 14, 0, 1]))], [0.39192969, 0.59041051, 0.71359674]),
            ([("cICP", Data([9, 15, 0, 1]))], [0.39211805, 0.59052532, 0.71367673]),
            ([p3Primaries, gamma], [0.44569629, 0.57740983, 0.70954588]),
            ([gamma], [0.47251902, 0.57364112, 0.69750561]),
            ([standardGamma, standardPrimaries], [0.43529412, 0.53725490, 0.66666667]),
            ([standardGamma], [0.43529412, 0.53725490, 0.66666667])
        ]
        for (tags, expected) in cases {
            let doc = try open(png(8, 2, [111, 137, 170, 0, 0, 0], tags: tags))
            #expect(doc.colorProfile.origin == .embedded)
            let codes = try pixel(doc, 0)
            #expect(codes == [111, 137, 170, 255])
            let fromFile = try ICCConversion(from: doc.colorProfile.icc, to: WorkingColorProfile.sRGB.icc,
                                             intent: .relativeColorimetric)
            let result = fromFile.convert(SIMD4(Double(codes[0]), Double(codes[1]), Double(codes[2]), 0) / 255)
            for channel in 0..<3 {
                #expect(abs(result[channel] - expected[channel]) < 0.00012, "Chunks: \(tags)")
            }
        }
    }

    @Test func heifICCPrecedesCodedColorAndUsesOnlyThePrimaryItem() throws {
        func box(_ name: String, _ contents: Data) -> Data {
            numbers(UInt32(8 + contents.count)) + Data(name.utf8) + contents
        }
        let coded = box("colr", Data("nclx".utf8) + Data([0, 12, 0, 13, 0, 0, 128]))
        let icc = box("colr", Data("prof".utf8) + WorkingColorProfile.adobeRGB.bytes)
        let primary = box("pitm", Data([0, 0, 0, 0, 0, 1]))
        func taggedContainer(_ properties: [UInt8], other: UInt8) -> Data {
            let association = numbers(0, 2) + Data([0, 1, UInt8(properties.count)]) + Data(properties) + Data([0, 2, 1, other])
            let itemProperties = box("iprp", box("ipco", coded + icc) + box("ipma", association))
            return box("meta", numbers(0) + primary + itemProperties)
        }
        let codedOnly = try RasterColorTag.read(taggedContainer([1], other: 2), container: .heif)
        #expect(try codedOnly?.bytes(gray: false) == WorkingColorProfile.displayP3.bytes)
        for order: [UInt8] in [[1, 2], [2, 1]] {
            let both = try RasterColorTag.read(taggedContainer(order, other: 1), container: .heif)
            #expect(try both?.bytes(gray: false) == WorkingColorProfile.adobeRGB.bytes)
        }
    }

    @Test func pngTagReaderStopsAtImageDataAndChecksColorCRC() throws {
        var data = try png(8, 2, [17, 137, 239, 200, 70, 50], tags: [("cICP", Data(p3))])
        let idat = try #require(data.range(of: Data("IDAT".utf8)))
        data.replaceSubrange(idat.lowerBound - 4..<idat.lowerBound, with: numbers(1 << 30))
        let tag = try RasterColorTag.read(data, container: .png)
        #expect(try tag?.bytes(gray: false) == WorkingColorProfile.displayP3.bytes)
        let cicp = try #require(data.range(of: Data("cICP".utf8)))
        data[cicp.upperBound + 4] ^= 1
        #expect(try RasterColorTag.read(data, container: .png) == nil)
    }

    private func pixel(_ document: Document, _ x: Int) throws -> [UInt8] {
        #expect(document.pixelFormat == .rgba8)
        let tile = try #require(document.activeLayer?.raster?.surface.tiles[TileCoord(x: 0, y: 0)])
        return tile.withUnsafeBytes { Array($0[x * 4..<x * 4 + 4]) }
    }

    private func open(_ data: Data, extension suffix: String = "png") throws -> Document {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(suffix)")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try DocumentIO.read(from: url)
    }

    private func png(_ depth: Int, _ layout: Int, _ row: [UInt8], tags: [(String, Data)]) throws -> Data {
        let header = numbers(2, 1) + Data([UInt8(depth), UInt8(layout), 0, 0, 0])
        let body = try compress(Data([0] + row))
        var data = Data([137, 80, 78, 71, 13, 10, 26, 10])
        for (name, bytes) in [("IHDR", header)] + tags + [("IDAT", body), ("IEND", Data())] {
            let chunk = Data(name.utf8) + bytes
            let crc = chunk.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(chunk.count)) }
            data.append(numbers(UInt32(bytes.count)))
            data.append(chunk)
            data.append(numbers(UInt32(crc)))
        }
        return data
    }

    private func numbers(_ values: UInt32...) -> Data {
        var data = Data()
        for value in values { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private func compress(_ data: Data) throws -> Data {
        var size = compressBound(uLong(data.count))
        var output = Data(count: Int(size))
        let result = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compress2(target.bindMemory(to: UInt8.self).baseAddress, &size,
                          source.bindMemory(to: UInt8.self).baseAddress, uLong(source.count), Z_BEST_SPEED)
            }
        }
        try #require(result == Z_OK)
        return output.prefix(Int(size))
    }
}
