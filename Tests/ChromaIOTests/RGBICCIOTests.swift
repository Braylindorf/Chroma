import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import ImageIO
import PrismColorCatalog
import PrismColorCore
import Testing

@Suite struct RGBICCIOTests {
    private static let profileIDs = ["custom", "rgb.prophoto", "rgb.2020-24"]

    private func profile(_ id: String) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id == "custom" ? "rgb.prophoto" : id))
        guard case .generated(_, .working(.rgb(let encoding))) = entry.provenance else {
            throw ColorError("Expected a generated RGB characterization")
        }
        let bytes: Data
        if id == "custom" {
            bytes = try ICCWriter.rgb(encoding, red: .gamma(1.765625), green: .gamma(1.875), blue: .gamma(1.9375),
                                      description: "Chroma ICC test", copyright: "Chroma").bytes
        } else {
            let resolved = CatalogResolver(files: []).resolve(entry)
            guard case .available(let icc, _) = resolved.availability else {
                throw ColorError("Expected catalog profile bytes")
            }
            bytes = icc.bytes
        }
        return try WorkingColorProfile(bytes: bytes, origin: .assigned)
    }

    @Test(arguments: profileIDs, [ExportFormat.png, .jpeg, .tiff, .heic, .psd, .chroma])
    func preservingWorkingProfile(_ id: String, _ format: ExportFormat) throws {
        let profile = try profile(id)
        let size = IntSize(width: 48, height: 32)
        let patch = RGBA(r: 17.0 / 255, g: 249.0 / 255, b: 31.0 / 255)
        let document = Document(size: size, workingProfile: profile, background: patch)
        let flattened = PixelBuffer(width: size.width, height: size.height, fill: patch)
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("source." + format.fileExtension)
            var options = ExportOptions()
            options.quality = 1
            try DocumentIO.export(document: document, flattened: flattened, format: format, options: options, to: url)
            let loaded = try DocumentIO.read(from: url)
            #expect(loaded.colorProfile.bytes == profile.bytes)
            #expect(loaded.colorProfile.origin == (format == .chroma ? .assigned : .embedded))

            let center = IntPoint(x: size.width / 2, y: size.height / 2)
            let expected = format == .jpeg || format == .heic
                ? try imageIODecodedRGB(url, at: center) : [17, 249, 31, 255]
            #expect(try storedRGBA(loaded, at: center) == expected)

            let saved = dir.appendingPathComponent("saved." + format.fileExtension)
            let raster = try #require(loaded.activeLayer?.raster)
            try DocumentIO.export(document: loaded, flattened: raster.read(documentRect: loaded.bounds),
                                  format: format, options: options, to: saved)
            let savedData = try Data(contentsOf: saved)
            if let container = rasterContainer(format) {
                #expect(try RasterICC.read(savedData, container: container) == profile.bytes)
            }
            let reopened = try DocumentIO.read(from: saved)
            #expect(reopened.colorProfile.bytes == profile.bytes)
            if format != .jpeg && format != .heic {
                #expect(try storedRGBA(reopened, at: center) == expected)
            }
        }
    }

    @MainActor
    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."))
    func avifEmbedsTheExactCustomICC() throws {
        let custom = try profile("custom")
        let pixels = PixelBuffer(width: 19, height: 15, fill: RGBA(r: 0.32, g: 0.46, b: 0.53, a: 0.75))
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("custom.avif")
            try DocumentIO.export(pixels, workingProfile: custom, resolution: 72, format: .avif, options: .init(), to: url)
            #expect(try RasterICC.read(Data(contentsOf: url), container: .heif) == custom.bytes)
            let result = try DocumentIO.read(from: url)
            #expect(result.colorProfile.bytes == custom.bytes)
            let raster = try #require(result.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 9, y: 7)), pixels.pixel(9, 7), tolerance: 0.025)
        }
    }

    @Test func legacyRGBKeepsItsNamedSpaceAndCodes() throws {
        let url = try #require(Bundle.module.url(forResource: "LegacyDisplayP3", withExtension: "chroma", subdirectory: "Fixtures"))
        let document = try DocumentIO.read(from: url)
        #expect(document.colorProfile.bytes == WorkingColorProfile.displayP3.bytes)
        #expect(document.colorSpace == ColorProfile.displayP3.cgColorSpace)
        #expect(try storedRGBA(document, at: .zero) == [17, 137, 239, 255])
    }

    @Test func missingAndInvalidProfiles() throws {
        let size = IntSize(width: 3, height: 3)
        let tagged = Document(size: size)
        let flat = PixelBuffer(width: size.width, height: size.height, fill: .white)
        var untaggedOptions = ExportOptions()
        untaggedOptions.embedColorProfile = false
        try withIOTestDirectory { dir in
            for format in [ExportFormat.png, .jpeg, .psd] {
                let url = dir.appendingPathComponent("untagged." + format.fileExtension)
                try DocumentIO.export(document: tagged, flattened: flat, format: format, options: untaggedOptions, to: url)
                let decoded = try DocumentIO.read(from: url)
                #expect(decoded.colorProfile.origin == .assumed)
                #expect(decoded.colorProfile.digest == WorkingColorProfile.sRGB.digest)
            }

            var untagged = tagged
            untagged.colorProfile = .system(.sRGB, origin: .assumed, intentionallyUntagged: true)
            let url = dir.appendingPathComponent("intentionally-untagged.psd")
            try DocumentIO.writePSD(untagged, flattened: flat, to: url)
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.colorProfile.origin == .assumed)
            #expect(reopened.colorProfile.intentionallyUntagged)

            let png = try #require(DocumentIO.encodePNG(flat, colorProfile: .sRGB))
            let invalid = try RasterICCExport.exact(Data(repeating: 0, count: 144), in: png, container: .png)
            let badURL = dir.appendingPathComponent("invalid.png")
            try invalid.write(to: badURL)
            #expect(throws: (any Error).self) { try DocumentIO.read(from: badURL) }

            let gray = try ICCWriter.gray(white: .d65, curve: .gamma(2.2), description: "Chroma gray test", copyright: "Chroma")
            try RasterICCExport.exact(gray.bytes, in: png, container: .png).write(to: badURL)
            #expect(throws: (any Error).self) { try DocumentIO.read(from: badURL) }
        }
    }

    @Test func psbPreservesAnEmbeddedProfileAndTheUntaggedFlagIndependently() throws {
        let original = try profile("rgb.2020-24")
        let tagged = try WorkingColorProfile(bytes: original.bytes, origin: .embedded, intentionallyUntagged: true)
        let document = Document(size: IntSize(width: 3, height: 3), workingProfile: tagged, background: .black)
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("wide.psb")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 3, height: 3, fill: .black), to: url)
            var header = ByteReader(try Data(contentsOf: url))
            try header.skip(4)
            #expect(try header.u16() == 2)
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.colorProfile == tagged)
            #expect(try storedRGBA(reopened, at: .zero) == [0, 0, 0, 255])
        }
    }

    @Test func integer16RetainsNeighboringWords() throws {
        let profile = try profile("rgb.prophoto")
        let samples: [UInt16] = [32767, 32768, 32769]
        var bytes = Data()
        for value in samples { bytes.appendBE(value) }
        bytes.appendBE(UInt16.max)
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(CGImage(width: 1, height: 1, bitsPerComponent: 16, bitsPerPixel: 64,
                                       bytesPerRow: 8, space: profile.cgColorSpace,
                                       bitmapInfo: [.byteOrder16Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)],
                                       provider: provider, decode: nil,
                                       shouldInterpolate: false, intent: .defaultIntent))
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("half.png")
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            try #require(CGImageDestinationFinalize(destination))
            let opened = try DocumentIO.read(from: url)
            #expect(opened.bitDepth == .sixteen)
            #expect(opened.activeLayer?.raster?.exact16Pixel(at: .zero) == SIMD4(32767, 32768, 32769, UInt16.max))
        }
    }

    private func rasterContainer(_ format: ExportFormat) -> RasterICC.Container? {
        switch format {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heif
        case .tiff: .tiff
        default: nil
        }
    }

    private func storedRGBA(_ document: Document, at p: IntPoint) throws -> [UInt8] {
        let tile = try #require(document.activeLayer?.raster?.surface.tiles[TileCoord(x: 0, y: 0)])
        let offset = (p.y * Tile.size + p.x) * 4
        return tile.withUnsafeBytes { Array($0[offset..<offset + 4]) }
    }

    private func imageIODecodedRGB(_ url: URL, at point: IntPoint) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil))
        let space = try #require(image.colorSpace)
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: image.width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let start = (point.y * image.width + point.x) * 4
        let raw = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return [raw[start], raw[start + 1], raw[start + 2], 255]
    }
}
