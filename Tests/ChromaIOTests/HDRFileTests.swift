import ChromaCore
@testable import ChromaIO
import Foundation
import ImageIO
import PrismColorCore
import Testing

@Suite(.serialized) struct HDRFileTests {
    static let values: [SIMD4<Float>] = [
        [3.1415927, -0.31234568, Float.leastNonzeroMagnitude, 0.375],
        [Float(bitPattern: 0x3f800001), 19.253147, -0.0000025436, 1],
    ]
    static let p3: [Float] = [0.68, 0.32, 0.265, 0.69, 0.15, 0.06, 0.3127, 0.329]

    @Test func openIndependentFullFloatEXR() throws {
        let bytes = exr()
        let doc = try open(bytes, "exr")
        #expect(doc.bitDepth == .thirtyTwo && doc.colorMode == .rgb)
        #expect(doc.colorProfile.toneGamma == 1)
        #expect(doc.colorProfile.origin == .embedded)
        let reference = try linearProfile(Self.p3)
        #expect(doc.colorProfile.icc.colorants == reference.icc.colorants)
        #expect(try pixels(doc).map(bits) == Self.values.map(bits))
    }

    @Test func openIndependentlyCompressedEXR() throws {
        // ZIPS of one 64-pixel A/B/G/R row. The predictor and byte shuffle were applied to
        // the planar raw bytes before zlib compression, independently of Chroma's writer.
        let zipped = Data([120, 156, 99, 112, 56, 48, 160, 240, 96, 125, 227, 128, 66, 183, 200, 229,
                           3, 10, 247, 188, 19, 26, 80, 104, 190, 207, 105, 96, 97, 195, 192, 130,
                           236, 224, 181, 3, 10, 47, 110, 244, 31, 80, 8, 0, 31, 241, 255, 208])
        let doc = try open(exr(width: 64, zips: zipped), "exr")
        #expect(try pixels(doc).map(bits) == Array(repeating: bits(Self.values[0]), count: 64))
        var corrupt = zipped
        corrupt[0] = 0
        #expect(throws: IOError.self) { try open(exr(width: 64, zips: corrupt), "exr") }
    }

    @Test func theDisplayWindowIsTheCanvas() throws {
        // The stored pixels are at (-2, -7) and (-1, -7).
        let inside = try open(exr(display: [-3, -9, 1, -6]), "exr")
        #expect(inside.size == IntSize(width: 5, height: 4))
        var expected = Array(repeating: SIMD4<Float>.zero, count: 20)
        expected.replaceSubrange(11...12, with: Self.values)
        #expect(try pixels(inside).map(bits) == expected.map(bits))

        // Pixels outside the frame are kept on the layer.
        let overscan = try open(exr(display: [-1, -7, -1, -7]), "exr")
        #expect(overscan.size == IntSize(width: 1, height: 1))
        #expect(try pixels(overscan).map(bits) == [bits(Self.values[1])])
        guard case .pixels(let raster) = try #require(overscan.layers.first).content else { Issue.record("not a raster"); return }
        #expect(raster.readFloatPixels(in: IntRect(x: -1, y: 0, width: 1, height: 1)).map(bits) == [bits(Self.values[0])])

        #expect(throws: IOError.self) { try open(exr(display: [0, 0, -1, 0]), "exr") }
        #expect(throws: IOError.self) { try open(exr(display: [.min, 0, .max, 0]), "exr") }
    }

    @Test func openIndependentGrayscaleEXR() throws {
        let doc = try open(exr(grayscale: true, chromaticities: nil), "exr")
        let reference = try linearProfile([0.64, 0.33, 0.30, 0.60, 0.15, 0.06, 0.3127, 0.329])
        #expect(doc.colorProfile.icc.colorants == reference.icc.colorants)
        #expect(doc.colorProfile.origin == .assumed)
        #expect(doc.bitDepth == .thirtyTwo && doc.colorMode == .rgb)
        #expect(try pixels(doc) == Self.values.map { SIMD4($0.y, $0.y, $0.y, 1) })
    }

    @Test func openIndependentRadianceWithCumulativeExposureAndColorCorrection() throws {
        var data = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\nEXPOSURE=4\nEXPOSURE=0.5\nCOLORCORR=0.5 2 1\nCOLORCORR=1 1 2\nPRIMARIES=0.68 0.32 0.265 0.69 0.15 0.06 0.3127 0.329\n\n-Y 1 +X 8\n".utf8)
        data.append(contentsOf: [2, 2, 0, 8, 136, 128, 136, 64, 136, 32, 136, 132])
        let doc = try open(data, "hdr")
        #expect(doc.bitDepth == .thirtyTwo && doc.colorMode == .rgb)
        let reference = try linearProfile(Self.p3)
        #expect(doc.colorProfile.icc.colorants == reference.icc.colorants)
        #expect(try pixels(doc) == Array(repeating: SIMD4(8.03125, 1.0078125, 0.5078125, 1), count: 8))
    }

    @Test func rejectTruncationAndInvalidDimensions() throws {
        let hdr = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 8\n".utf8)
            + Data([2, 2, 0, 8, 136, 128, 136, 64, 136, 32, 136, 132])
        for (data, ext) in [(exr(), "exr"), (hdr, "hdr")] {
            for length in stride(from: 0, to: data.count, by: 3) {
                #expect(throws: IOError.self, "\(ext) at \(length)") { try open(data.prefix(length), ext) }
            }
        }
        #expect(throws: IOError.self) { try open(exr(width: .max), "exr") }
        let badHDR = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 9223372036854775807\n".utf8)
        #expect(throws: IOError.self) { try open(badHDR, "hdr") }
    }

    @Test(arguments: [ExportFormat.exr, .hdr], [0.01, 4.0])
    func scaledHDRRetainsExtendedSamples(format: ExportFormat, scale: Double) throws {
        let sample = SIMD4<Float>(8.25, 2.5, 0.125, 0.75)
        let size = IntSize(width: 5, height: 6)
        let input = HDRTestBands(size, Array(repeating: sample, count: size.width * size.height))
        let source = try linearProfile(Self.p3)
        var options = ExportOptions()
        options.scale = scale
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("scaled." + format.fileExtension)
            try DocumentIO.export(document: document(size: size, profile: source), composite: input,
                                  format: format, options: options, to: url)
            let decoded = try DocumentIO.read(from: url)
            #expect(decoded.size == (scale < 1 ? IntSize(width: 1, height: 1) : IntSize(width: 20, height: 24)))
            let samples = try pixels(decoded)
            try #require(samples.count == decoded.bounds.area)
            if format == .exr {
                #expect(samples.allSatisfy { $0 == sample })
            } else {
                let expected = SIMD4<Float>(8.5, 2.75, 0.375, 1)
                #expect(samples.allSatisfy { sample in (0..<4).allSatisfy { abs(sample[$0] - expected[$0]) <= 0.0625 } })
            }
        }
    }

    @Test(arguments: ["exr", "hdr"])
    func formatsAreAvailableForRGBButNotInks(extension ext: String) throws {
        let format = try #require(ExportFormat(rawValue: ext))
        #expect(format.unavailableReason(in: .rgb) == nil)
        #expect(format.unavailableReason(in: .cmyk) != nil)
        #expect(format.supportsTransparency == (ext == "exr"))
    }

    @Test(arguments: [false, true])
    func exrRoundTripsAssociatedSamplesAtTheRequestedPrecision(half: Bool) throws {
        let source = try linearProfile(Self.p3)
        let size = IntSize(width: 2, height: 2)
        let samples = Self.values + [SIMD4(0.125, -0.25, -0.0, 0), SIMD4(400_000, -17.3, 0.125, 1)]
        var options = ExportOptions()
        options.exrPrecision = half ? .half : .full
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("roundtrip.exr")
            try DocumentIO.export(document: document(size: size, profile: source), composite: HDRTestBands(size, samples),
                                  format: .exr, options: options, to: url)
            let reopened = try DocumentIO.read(from: url)
            let expected = half ? samples.map { p in SIMD4(Float(Float16(p.x)), Float(Float16(p.y)),
                                                           Float(Float16(p.z)), Float(Float16(p.w))) } : samples
            #expect(try pixels(reopened).map(bits) == expected.map(bits))
            let imageSource = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
            #expect(properties[kCGImagePropertyDepth] as? Int == (half ? 16 : 32))
            let before = try #require(HDRChromaticities(profile: source))
            let after = try #require(HDRChromaticities(profile: reopened.colorProfile))
            for (a, b) in zip(before.values, after.values) { #expect(abs(a - b) < 0.0001) }
        }
    }

    @Test func exrDecodesTheWorkingTRCBeforeAssociatingLinearLight() throws {
        let size = IntSize(width: 1, height: 1)
        let bands = HDRTestBands(size, [SIMD4(0.25, 0.125, 0.0625, 0.5)])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("linear.exr")
            try DocumentIO.export(document: document(size: size, profile: .sRGB), composite: bands,
                                  format: .exr, options: .init(), to: url)
            let reopened = try DocumentIO.read(from: url)
            let actual = try #require(try pixels(reopened).first)
            let expected = [0.5, 0.25, 0.125].map { Float(0.5 * pow(($0 + 0.055) / 1.055, 2.4)) }
            for i in 0..<3 { #expect(abs(actual[i] - expected[i]) < 0.00002) }
            #expect(actual.w == 0.5 && reopened.colorProfile.toneGamma == 1)
        }
    }

    @Test(arguments: [7, 8, 301, 32767, 32768])
    func radianceRoundTripUsesRunsLiteralsAndFlatRows(width: Int) throws {
        let size = IntSize(width: width, height: 2)
        let source = try linearProfile(Self.p3)
        let samples = (0..<(width * 2)).map { index -> SIMD4<Float> in
            if index >= width { return [0, 0, 0, 0] }
            if index > 160 { return [3.5, 0.25, 0.75, 1] }
            return [8.25, Float(index % 128) / 16, -1, 0.5]
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("radiance.hdr")
            try DocumentIO.export(document: document(size: size, profile: source), composite: HDRTestBands(size, samples),
                                  format: .hdr, options: .init(), to: url)
            let data = try Data(contentsOf: url)
            let header = try #require(data.range(of: Data("-Y 2 +X \(width)\n".utf8)))
            let scanline = data.dropFirst(header.upperBound)
            if (8...32767).contains(width) {
                #expect(Array(scanline.prefix(4)) == [2, 2, UInt8(width >> 8), UInt8(truncatingIfNeeded: width)])
                if width > 160 { #expect(scanline.count < size.width * size.height * 4) }
            } else {
                #expect(scanline.count == size.width * size.height * 4)
            }
            let reopened = try DocumentIO.read(from: url)
            let decoded = try pixels(reopened)
            try #require(decoded.count == samples.count)
            let beforeXY = try #require(HDRChromaticities(profile: source))
            let afterXY = try #require(HDRChromaticities(profile: reopened.colorProfile))
            for (before, after) in zip(beforeXY.values, afterXY.values) { #expect(abs(before - after) < 0.0001) }
            var maxError: Float = 0
            for (old, new) in zip(samples, decoded) {
                for c in 0..<3 { maxError = max(maxError, abs(new[c] - max(0, old[c] + 1 - old.w))) }
                maxError = max(maxError, abs(new.w - 1))
            }
            #expect(maxError <= 0.03125)
        }
    }

    @Test func radianceReadsTransposedLegacyRepeatAndRejectsMalformedPackets() throws {
        let line = "#?RGBE\r\nFORMAT=32-bit_rle_rgbe\r\n\r\n-X 2 +Y 257\r\n"
        var data = Data(line.utf8)
        data.append(contentsOf: [128, 64, 32, 130, 1, 1, 1, 0, 1, 1, 1, 1,
                                192, 64, 32, 130, 1, 1, 1, 0, 1, 1, 1, 1])
        let reopened = try open(data, "hdr")
        #expect(reopened.size == IntSize(width: 2, height: 257))
        let decoded = try pixels(reopened)
        #expect(decoded[0].x == 3.0078125 && decoded[1].x == 2.0078125)
        #expect(decoded[512] == decoded[0] && decoded[513] == decoded[1])
        #expect(reopened.colorProfile.origin == .assumed)
        let format = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 8\n".utf8)
        for packet: [UInt8] in [[2, 2, 0, 7], [2, 2, 0, 8, 0], [2, 2, 0, 8, 137, 7], [1, 1, 1, 8]] {
            #expect(throws: IOError.self) { try open(format + Data(packet), "hdr") }
        }
    }

    @Test(arguments: ["exr", "hdr"])
    func hdrExportIsAtomicWhenACompositeFails(extension ext: String) throws {
        let format = try #require(ExportFormat(rawValue: ext))
        let size = IntSize(width: 1, height: 2)
        let source = try linearProfile(Self.p3)
        let bands = HDRTestBands(size, Self.values, failOn: 1)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("original." + ext)
            let original = Data("Existing file".utf8)
            try original.write(to: url)
            #expect(throws: IOError.self) {
                try DocumentIO.export(document: document(size: size, profile: source), composite: bands,
                                      format: format, options: .init(), to: url)
            }
            #expect(try Data(contentsOf: url) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["original." + ext])
        }
    }

    private func document(size: IntSize, profile: WorkingColorProfile) -> Document {
        Document(size: size, workingProfile: profile, pixelFormat: .rgba32f)
    }

    private func open(_ data: Data, _ ext: String) throws -> Document {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try DocumentIO.read(from: url)
    }

    private func pixels(_ doc: Document) throws -> [SIMD4<Float>] {
        let raster = try #require(doc.activeLayer?.raster)
        guard raster.surface.format == .rgba32f else { return [] }
        return raster.readFloatPixels(in: doc.bounds)
    }

    private func bits(_ pixel: SIMD4<Float>) -> [UInt32] { (0..<4).map { pixel[$0].bitPattern } }

    private func linearProfile(_ xy: [Float]) throws -> WorkingColorProfile {
        let encoding = try RGBEncoding(red: Chromaticity(Double(xy[0]), Double(xy[1])),
                                       green: Chromaticity(Double(xy[2]), Double(xy[3])),
                                       blue: Chromaticity(Double(xy[4]), Double(xy[5])),
                                       tone: GrayEncoding(white: Chromaticity(Double(xy[6]), Double(xy[7])), transfer: .gamma(1)))
        let icc = try ICCWriter.rgb(encoding, description: "Fixture", copyright: "Chroma")
        return try WorkingColorProfile(bytes: icc.bytes, origin: .embedded)
    }

    /// Single scanline with a negative data-window origin and independently packed planar channels.
    private func exr(width: Int32 = 2, grayscale: Bool = false, chromaticities: [Float]? = HDRFileTests.p3,
                     display: [Int32]? = nil, zips: Data? = nil) -> Data {
        func word<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        func cString(_ value: String) -> Data { Data(value.utf8) + Data([0]) }
        func attr(_ name: String, _ type: String, _ body: Data) -> Data {
            cString(name) + cString(type) + word(Int32(body.count)) + body
        }
        let channels: [(String, Int)] = grayscale ? [("Y", 1)] : [("A", 3), ("B", 2), ("G", 1), ("R", 0)]
        var channelList = Data(), samples = Data()
        for (name, index) in channels {
            channelList += cString(name) + word(Int32(2)) + Data([0, 0, 0, 0]) + word(Int32(1)) + word(Int32(1))
            for pixel in Self.values { samples += word(pixel[index].bitPattern) }
        }
        channelList.append(0)
        let window = [Int32(-2), -7, width - 3, -7].reduce(into: Data()) { $0 += word($1) }
        var data = Data([0x76, 0x2f, 0x31, 0x01, 2, 0, 0, 0])
        data += attr("channels", "chlist", channelList)
        data += attr("compression", "compression", Data([zips == nil ? 0 : 2]))
        data += attr("dataWindow", "box2i", window)
        data += attr("displayWindow", "box2i", display.map { $0.reduce(into: Data()) { $0 += word($1) } } ?? window)
        data += attr("lineOrder", "lineOrder", Data([0]))
        data += attr("pixelAspectRatio", "float", word(Float(1).bitPattern))
        data += attr("screenWindowCenter", "v2f", Data(repeating: 0, count: 8))
        data += attr("screenWindowWidth", "float", word(Float(1).bitPattern))
        if let chromaticities {
            data += attr("chromaticities", "chromaticities", chromaticities.reduce(into: Data()) { $0 += word($1.bitPattern) })
        }
        data.append(0)
        data += word(UInt64(data.count + 8))
        let payload = zips ?? samples
        data += word(Int32(-7)) + word(Int32(payload.count)) + payload
        return data
    }
}

private final class HDRTestBands: CompositeBandSource {
    let size: IntSize
    private let pixels: [SIMD4<Float>]
    private let failOn: Int?

    init(_ size: IntSize, _ pixels: [SIMD4<Float>], failOn: Int? = nil) {
        self.size = size
        self.pixels = pixels
        self.failOn = failOn
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if row == failOn { throw IOError.writeFailed("missing test row") }
        try pixels.withUnsafeBytes { raw in
            let stride = size.width * 16
            let bytes = UnsafeRawBufferPointer(rebasing: raw[(row * stride)..<((row + 1) * stride)])
            var band = CompositeBand(rows: row..<(row + 1), bytesPerRow: stride, pixels: bytes)
            band.format = .rgba32f
            try consume(band)
        }
    }
}
