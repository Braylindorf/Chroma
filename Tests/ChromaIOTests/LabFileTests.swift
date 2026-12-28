import ChromaCore
@testable import ChromaIO
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

/// Generic Lab is generated at export time. Only the ICC creation date can differ.
func sameGeneratedLabProfile(_ first: Data, _ second: Data) throws -> Bool {
    guard try ICCProfile(bytes: first).colorModel == .lab,
          try ICCProfile(bytes: second).colorModel == .lab else { return false }
    return first.prefix(24) == second.prefix(24) && first.dropFirst(36) == second.dropFirst(36)
}

@Suite struct LabFileTests {
    private static let corpus = ProcessInfo.processInfo.environment["CHROMA_PSD_CORPUS"]
        .map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("psd-lab") }
        ?? URL(fileURLWithPath: "Local/psd-lab")

    private static func working(_ id: String) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Missing catalog profile \(id)")
        }
        return try WorkingColorProfile(bytes: profile.bytes, origin: .assumed)
    }

    private static let psd8: [SIMD3<UInt8>] = [
        [0, 128, 128], [255, 128, 128], [128, 128, 128], [128, 255, 0],
        [128, 0, 255], [64, 168, 68], [192, 98, 148],
    ]
    private static let psd16: [SIMD3<UInt16>] = [
        [0, 32768, 32768], [65535, 32768, 32768], [32768, 32768, 32768], [32768, 65279, 0],
        [32768, 0, 65279], [16384, 43007, 17408], [49151, 25088, 37887],
    ]
    private static let tiff8: [SIMD3<UInt8>] = [
        [0, 0, 0], [255, 0, 0], [128, 0, 0], [128, 127, 128],
        [128, 128, 127], [64, 40, 196], [192, 226, 20],
    ]
    private static let tiff16: [SIMD3<UInt16>] = [
        [0, 0, 0], [65535, 0, 0], [32768, 0, 0], [32768, 32512, 32768],
        [32768, 32768, 32512], [16384, 10240, 50176], [49151, 57856, 5120],
    ]

    private func decoded(_ document: Document, at x: Int) throws -> SIMD4<Double> {
        let raster = try #require(document.activeLayer?.raster)
        let point = IntPoint(x: x, y: 0)
        if let words = raster.exact16Pixel(at: point) { return SIMD4<Double>(words) / 65535 }
        return SIMD4<Double>(RGBA(premultiplied: raster.pixel(atDocument: point)).simd)
    }

    @Test(.enabled(if: ["lab8.psd", "lab16.psd", "lab8.tif", "lab16.tif"].allSatisfy {
        FileManager.default.fileExists(atPath: corpus.appendingPathComponent($0).path)
    }, "Local Lab fixtures are unavailable"), arguments: ["lab8.psd", "lab16.psd", "lab8.tif", "lab16.tif"])
    func labFixtureFiles(_ name: String) throws {
        let url = Self.corpus.appendingPathComponent(name)
        let isPSD = url.pathExtension == "psd"
        let wide = name.contains("16")
        let encoding: LabEncoding = isPSD ? .psd : .tiffCIELab
        let expected = wide
            ? (isPSD ? Self.psd16 : Self.tiff16).map(encoding.decode)
            : (isPSD ? Self.psd8 : Self.tiff8).map(encoding.decode)
        let working = try Self.working("rgb.prophoto")
        let settings = InkConversionSettings(compensateBlack: false)
        let document = try DocumentIO.read(from: url, labProfile: { _ in working }, labConversion: settings)
        #expect(document.colorMode == .lab && document.bitDepth == (wide ? .sixteen : .eight))
        #expect(document.colorProfile.digest == working.digest)
        let toLab = try LabConversion(profile: working.apple, direction: .deviceToLab, options: settings.options())
        let fromLab = try LabConversion(profile: working.apple, direction: .labToDevice, options: settings.options())
        let maximum = wide ? 65535.0 : 255.0
        for (x, lab) in expected.enumerated() {
            let actual = try decoded(document, at: x)
            let rgb = try fromLab.convert(SIMD4(lab, 0))
            let quantized = SIMD4<Double>((0..<4).map { (clamp(rgb[$0], 0, 1) * maximum).rounded() / maximum })
            for c in 0..<3 { #expect(abs(actual[c] - quantized[c]) <= 1.01 / maximum, "\(name) patch \(x) channel \(c)") }
            let readback = try toLab.convert(actual)
            let reference = try toLab.convert(quantized)
            #expect(Colorimetry.deltaE76(lab3(readback), lab3(reference)) <= (wide ? 0.006 : 0.3), "\(name) patch \(x)")
        }
    }

    @Test(arguments: ["rgb.srgb", "rgb.1998", "rgb.prophoto", "gray"], [BitDepth.eight, .sixteen])
    func modeRoundTrip(_ id: String, depth: BitDepth) throws {
        let gray = id == "gray"
        let source = try gray ? WorkingColorProfile.genericGray() : Self.working(id)
        let carrier = gray ? WorkingColorProfile.sRGB : source
        let size = IntSize(width: 9, height: 1)
        var raster = RasterContent(format: depth.pixelFormat)
        let values = (0..<size.width).map { x -> SIMD4<UInt16> in
            let r = UInt16(7334 * x + 613)
            return SIMD4(r, gray ? r : 42139, gray ? r : 16567, x == 2 ? 0 : 51417)
        }
        if depth == .sixteen {
            values.withUnsafeBytes { raster.writeExact16Words(in: IntRect(size: size), from: $0.baseAddress!, preservingHiddenColor: true) }
        } else {
            let buffer = PixelBuffer(width: size.width, height: 1)
            var pixels = buffer
            for (x, color) in values.enumerated() {
                var rgba = RGBA(SIMD4<Float>(color) / 65535)
                rgba.a = 1
                pixels.setPixel(x, 0, rgba.premultiplied)
            }
            raster = RasterContent(buffer: pixels, format: .rgba8)
        }
        var document = Document(size: size, workingProfile: source, pixelFormat: depth.pixelFormat,
                                layers: [Layer(name: "Patches", content: .pixels(raster))])
        document.colorMode = gray ? .grayscale : .rgb
        for settings in [InkConversionSettings(), .init(intent: .absoluteColorimetric, compensateBlack: false)] {
            let toLab = try LabConversion(profile: source.apple, direction: .deviceToLab, options: settings.options())
            let toRGB = try LabConversion(profile: carrier.apple, direction: .labToDevice, options: settings.options())
            let lab = try document.convertingLabMode(to: .lab, depth: depth, settings: settings)
            let rgb = try lab.convertingLabMode(to: .rgb, depth: depth, settings: settings)
            #expect(lab.pixelFormat == depth.pixelFormat && rgb.pixelFormat == depth.pixelFormat)
            let maxCode = depth == .sixteen ? 65535.0 : 255.0
            for x in 0..<size.width {
                let input = try decoded(document, at: x)
                let reference = try toRGB.convert(toLab.convert(input))
                let output = try decoded(rgb, at: x)
                #expect(output.w == input.w)
                for c in 0..<3 {
                    #expect(abs((output[c] * maxCode).rounded() - (clamp(reference[c], 0, 1) * maxCode).rounded()) <= 1)
                }
            }
        }
    }

    @Test(arguments: [ExportFormat.psd, .tiff])
    func wideCarrierPreservesLab(_ format: ExportFormat) throws {
        let source = Lab(70, -85, 70)
        let encoding: LabEncoding = format == .psd ? .psd : .tiffCIELab
        let codes = encoding.encode16(source)
        let wide = try Self.working("rgb.prophoto")
        let settings = InkConversionSettings(compensateBlack: false)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("wide." + format.fileExtension)
            if format == .tiff {
                try TIFFStripWriter.write(size: .init(width: 1, height: 1), colors: 3, alpha: false, depth: 16,
                                          photometric: 8, profile: nil, resolution: 72, compression: .none, to: url) { emit in
                    var bytes = Data()
                    for code in [codes.x, codes.y, codes.z] { bytes.appendBE(code) }
                    try emit(bytes, true)
                }
            } else {
                var bytes = Data("8BPS".utf8)
                bytes.appendBE(UInt16(1))
                bytes.append(Data(count: 6))
                bytes.appendBE(UInt16(3))
                for _ in 0..<2 { bytes.appendBE(UInt32(1)) }
                bytes.appendBE(UInt16(16))
                bytes.appendBE(UInt16(9))
                bytes.append(Data(count: 14)) // Three empty sections and raw compression.
                for code in [codes.x, codes.y, codes.z] { bytes.appendBE(code) }
                try bytes.write(to: url)
            }
            let target = encoding.decode(codes)
            for profile in [WorkingColorProfile.sRGB, wide] {
                let input = try DocumentIO.read(from: url, labProfile: { _ in profile }, labConversion: settings)
                let toLab = try LabConversion(profile: profile.apple, direction: .deviceToLab, options: settings.options())
                let returned = lab3(try toLab.convert(decoded(input, at: 0)))
                let distance = Colorimetry.deltaE2000(target, returned)
                print("Lab gamut \(format) \(profile.displayName): \(returned), ΔE00 \(distance)")
                if profile.digest == wide.digest { #expect(distance < 0.005) }
                else { #expect(distance > 2) }
            }
        }
    }

    @Test(arguments: [ExportFormat.psd, .tiff], [BitDepth.eight, .sixteen])
    func stableFileCodesRoundTrip(_ format: ExportFormat, depth: BitDepth) throws {
        let size = IntSize(width: 5, height: 1)
        let settings = InkConversionSettings(compensateBlack: false)
        var options = ExportOptions()
        options.labConversion = settings
        options.tiffCompression = .none
        var pixels = PixelBuffer(width: size.width, height: size.height)
        for (x, gray) in [Float(0), 0.25, 0.5, 0.75, 1].enumerated() {
            pixels.setPixel(x, 0, SIMD4(gray, gray, gray, 1))
        }
        let raster = RasterContent(buffer: pixels, format: depth.pixelFormat)
        var document = Document(size: size, pixelFormat: depth.pixelFormat,
                                layers: [Layer(name: "Gray patches", content: .pixels(raster))])
        document.colorMode = .lab
        try withIOTestDirectory { directory in
            let first = directory.appendingPathComponent("first." + format.fileExtension)
            let second = directory.appendingPathComponent("second." + format.fileExtension)
            try DocumentIO.export(document: document, composite: directComposite(raster, size: size),
                                  format: format, options: options, to: first)
            let reopened = try DocumentIO.read(from: first, labProfile: { _ in .sRGB }, labConversion: settings)
            let restored = try #require(reopened.activeLayer?.raster)
            try DocumentIO.export(document: reopened, composite: directComposite(restored, size: size),
                                  format: format, options: options, to: second)
            let firstCodes = try fileCodes(first, format: format, size: size, depth: depth.rawValue)
            let secondCodes = try fileCodes(second, format: format, size: size, depth: depth.rawValue)
            #expect(firstCodes == secondCodes)
            let encode = try LabConversion(profile: document.colorProfile.apple, direction: .deviceToLab,
                                           options: settings.options())
            let encoding: LabEncoding = format == .psd ? .psd : .tiffCIELab
            let reference = try (0..<size.width).map { x -> SIMD3<UInt16> in
                let lab = lab3(try encode.convert(decoded(document, at: x)))
                return depth == .eight ? SIMD3<UInt16>(clamping: encoding.encode8(lab)) : encoding.encode16(lab)
            }
            #expect(firstCodes == reference)
        }
    }

    /// A transparent black tile is empty although ICC Lab stores neutral chroma as the middle code. A transparent
    /// tile with another hidden color stays.
    @Test(arguments: [BitDepth.eight, .sixteen])
    func emptyTIFFTilesAreNotStored(_ depth: BitDepth) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("tiles.tiff")
            let full: UInt16 = depth == .eight ? 255 : 65535, neutral = full / 2 + 1
            let tiles: [SIMD4<UInt16>] = [[neutral, neutral, neutral, full], [0, neutral, neutral, 0], [neutral, neutral, neutral, 0]]
            let size = IntSize(width: tiles.count * Tile.size, height: 2)
            try TIFFStripWriter.write(size: size, colors: 3, alpha: true, depth: depth.rawValue, photometric: 9,
                                      profile: nil, resolution: 72, compression: .none, to: url) { emit in
                for _ in 0..<size.height {
                    var row = Data()
                    for x in 0..<size.width {
                        let pixel = tiles[x / Tile.size]
                        for c in 0..<4 { depth == .eight ? row.append(UInt8(pixel[c])) : row.appendBE(pixel[c]) }
                    }
                    try emit(row, false)
                }
            }
            let document = try DocumentIO.read(from: url)
            #expect(document.colorMode == .lab && document.bitDepth == depth)
            let raster = try #require(document.activeLayer?.raster)
            #expect(raster.surface.tiles.keys.map(\.x).sorted() == [0, 2])
            #expect(raster.pixel(atDocument: IntPoint(x: 5, y: 1)).w == 1)
        }
    }

    private func directComposite(_ raster: RasterContent, size: IntSize) -> any CompositeBandSource {
        FloatComposite(size: size, values: (0..<size.width).map { raster.pixel(atDocument: .init(x: $0, y: 0)) })
    }

    private func fileCodes(_ url: URL, format: ExportFormat, size: IntSize, depth: Int) throws -> [SIMD3<UInt16>] {
        let bytes = try Data(contentsOf: url)
        if format == .psd {
            var reader = ByteReader(bytes)
            try reader.skip(12)
            let channels = try reader.u16()
            try reader.skip(12)
            for _ in 0..<3 {
                let length = try reader.u32()
                try reader.skip(length)
            }
            let planes = try PSDChannels.decode(&reader, width: size.width, height: size.height,
                                                count: channels, depth: depth, large: false)
            return (0..<size.width).map { x in
                SIMD3<UInt16>((0..<3).map {
                    UInt16(RasterICC.number(planes[$0], planes[$0].startIndex + x * depth / 8, depth / 8))
                })
            }
        }
        // The uncompressed TIFF writer puts its first strip directly after the classic header.
        let directory = try TIFFDirectory(bytes)
        let photo = try #require(directory.fields.first { RasterICC.number(bytes, $0, 2) == 262 })
        #expect(RasterICC.number(bytes, photo + 4 + directory.width, 2) == 8)
        let channels = try #require(directory.short(277, in: bytes))
        #expect(channels == 3)
        return (0..<size.width).map { x in
            SIMD3<UInt16>((0..<3).map { UInt16(RasterICC.number(bytes, 8 + (x * channels + $0) * depth / 8, depth / 8)) })
        }
    }

    private final class FloatComposite: CompositeBandSource {
        let size: IntSize
        let values: [SIMD4<Float>]

        init(size: IntSize, values: [SIMD4<Float>]) {
            self.size = size
            self.values = values
        }

        func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
            try values.withUnsafeBytes { bytes in
                var band = CompositeBand(rows: 0..<size.height, bytesPerRow: size.width * 16, pixels: bytes)
                band.format = .rgba32f
                try consume(band)
            }
        }
    }

    private func lab3(_ value: SIMD4<Double>) -> Lab { Lab(value.x, value.y, value.z) }

}
