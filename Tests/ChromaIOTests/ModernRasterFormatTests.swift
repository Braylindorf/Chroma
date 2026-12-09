import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import ChromaIO

@Suite struct ModernRasterFormatTests {
    @Test func openAndPlaceListTheModernRasterTypes() throws {
        let types = DocumentIO.readableTypes.map(\.identifier)
        for identifier in ["public.avif", "public.jpeg-xl", "public.jpeg-2000", "public.heif",
                           "com.adobe.photoshop-large-image"] {
            #expect(types.contains(identifier))
        }
        #expect(ExportFormat(rawValue: "jxl") == nil)
        #expect(ExportFormat(rawValue: "jp2") == nil)

        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try #require(NSDictionary(contentsOf: plistURL))
        let docTypes = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let imageTypes = try #require(docTypes.first { ($0["CFBundleTypeName"] as? String) == "Image" }?["LSItemContentTypes"] as? [String])
        #expect(imageTypes.contains("com.adobe.photoshop-large-image"))
        #expect(imageTypes.contains("public.heif"))
        let imported = try #require(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
        #expect(imported.contains { ($0["UTTypeIdentifier"] as? String) == "com.adobe.photoshop-large-image" })
    }

    @Test func avifAvailabilityMatchesImageIO() throws {
        let format = try #require(ExportFormat(rawValue: "avif"))
        let available = (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true
        #expect((format.unavailableReason(in: .rgb) == nil) == available)
        #expect(format.unavailableReason(in: .cmyk) != nil)
        if !available {
            let pixels = PixelBuffer(width: 1, height: 1, fill: .white)
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("unavailable.avif")
                #expect(throws: IOError.self) {
                    try DocumentIO.export(pixels, workingProfile: .sRGB, resolution: 72, format: format, options: .init(), to: url)
                }
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    @MainActor
    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."), arguments: [false, true], [false, true])
    func avifRoundTrip(embed: Bool, highDepth: Bool) throws {
        let format = try #require(ExportFormat(rawValue: "avif"))
        let sample = RGBA(r: 0.65, g: 0.42, b: 0.19, a: 0.61)
        let pixels = PixelBuffer(width: 17, height: 13, fill: sample)
        let profile = embed ? WorkingColorProfile.displayP3 : .sRGB
        var options = ExportOptions()
        options.embedColorProfile = embed
        options.sixteenBit = highDepth
        options.quality = 1
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("round-trip.avif")
            try DocumentIO.export(pixels, workingProfile: profile, resolution: 144, format: format, options: options, to: url)
            let bytes = try Data(contentsOf: url)
            let entry = try #require(try HEIFProfile.profile(in: bytes, includeCodedColor: true))
            if embed {
                let range = try #require(entry.payload)
                #expect(bytes.subdata(in: range) == profile.bytes)
            } else {
                #expect(entry.payload == nil)
                #expect(bytes[entry.color.body].starts(with: [0x6e, 0x63, 0x6c, 0x78, 0, 1, 0, 13]))
            }
            let properties = try ICCBoxes.children(bytes, in: entry.properties.body)
            let config = try #require(properties.first { $0.type == "av1C" })
            let depthFlags = bytes[config.body.lowerBound + 2] & 0x60
            #expect(depthFlags == (highDepth ? 0x40 : 0))
            let primaryPixels = try #require(properties.first { $0.type == "pixi" })
            let bits: UInt8 = highDepth ? 10 : 8
            #expect(bytes[primaryPixels.body].suffix(3).elementsEqual([bits, bits, bits]))

            let result = try DocumentIO.read(from: url)
            #expect(result.size == pixels.size)
            #expect(result.bitDepth == (highDepth ? .sixteen : .eight))
            #expect(abs(result.resolution - 144) < 0.1)
            let raster = try #require(result.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 8, y: 6)), sample.premultiplied, tolerance: 0.025)
            if embed { #expect(result.colorProfile.bytes == profile.bytes) }
        }
    }

    @MainActor
    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."), arguments: [false, true])
    func avifKeepsTheColorOfFaintPixels(highDepth: Bool) throws {
        let sample = RGBA(r: 0.65, g: 0.42, b: 0.19, a: 0.03)
        let pixels = PixelBuffer(width: 32, height: 32, fill: sample)
        var options = ExportOptions()
        options.sixteenBit = highDepth
        options.quality = 1
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("faint.avif")
            try DocumentIO.export(pixels, workingProfile: .sRGB, resolution: 72, format: .avif, options: options, to: url)
            let result = try DocumentIO.read(from: url)
            let pixel = try #require(result.activeLayer?.raster).pixel(atDocument: IntPoint(x: 16, y: 16))
            #expect(abs(pixel.w - 0.03) < 0.003)
            let color = [pixel.x, pixel.y, pixel.z].map { $0 / pixel.w }
            for (actual, expected) in zip(color, [sample.r, sample.g, sample.b]) { #expect(abs(actual - expected) < 0.012) }
        }
    }

    @MainActor
    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."))
    func avifScaleQualityAndMinimumSize() throws {
        let format = try #require(ExportFormat(rawValue: "avif"))
        var pixels = PixelBuffer(width: 257, height: 193)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let texture = Float((x * 163 ^ y * 271) & 255) / 255
                pixels.setPixel(x, y, SIMD4(texture, 0.5, 1 - texture, 1))
            }
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("quality.avif")
            var options = ExportOptions()
            options.scale = 0.5
            var sizes: [Int] = []
            for quality in [0.1, 1.0] {
                options.quality = quality
                try DocumentIO.export(pixels, workingProfile: .sRGB, resolution: 72, format: format, options: options, to: url)
                sizes.append(try Data(contentsOf: url).count)
                #expect(try DocumentIO.read(from: url).size == IntSize(width: 129, height: 97))
            }
            #expect(sizes[0] < sizes[1])

            let sample = RGBA(r: 0.62, g: 0.34, b: 0.12)
            let onePixel = PixelBuffer(width: 1, height: 1, fill: sample)
            options.scale = 1
            options.sixteenBit = true
            try DocumentIO.export(onePixel, workingProfile: .sRGB, resolution: 72, format: format, options: options, to: url)
            let result = try DocumentIO.read(from: url)
            #expect(result.size == onePixel.size)
            #expect(result.bitDepth == .sixteen)
            expectPixel(try #require(result.activeLayer?.raster).pixel(atDocument: .zero), sample.premultiplied,
                        tolerance: 0.02)
        }
    }

    @Test func jpeg2000OpensAndPlacesRawCodestream() throws {
        let boxed = try makeJPEG2000()
        let stream = try #require(try ICCBoxes.children(boxed, in: 0..<boxed.count).first { $0.type == "jp2c" })
        try checkOpenAndPlace(boxed.subdata(in: stream.body), ext: "j2k") { result in
            #expect(result.bitDepth == .eight)
            #expect(result.colorMode == .rgb)
            #expect(result.size == IntSize(width: 17, height: 13))
        }
    }

    @Test func jpeg2000UsesContainerResolution() throws {
        let boxed = try makeJPEG2000()
        let header = try #require(try ICCBoxes.children(boxed, in: 0..<boxed.count).first { $0.type == "jp2h" })
        let previous = try ICCBoxes.children(boxed, in: header.body).first { $0.type == "res " }
        let range = previous?.range ?? header.body.upperBound..<header.body.upperBound
        // Display resolution, 10,000 pixels per meter on both axes.
        let resolution: [UInt8] = [0, 0, 0, 26, 0x72, 0x65, 0x73, 0x20,
                                   0, 0, 0, 18, 0x72, 0x65, 0x73, 0x64,
                                   0x27, 0x10, 0, 1, 0x27, 0x10, 0, 1, 0, 0]
        var data = boxed
        data.replaceSubrange(range, with: resolution)
        var size = Data()
        size.appendBE(UInt32(header.range.count + resolution.count - range.count))
        let start = header.range.lowerBound
        data.replaceSubrange(start..<start + 4, with: size)
        try checkOpenAndPlace(data, ext: "jp2") { result in
            #expect(abs(result.resolution - 254) < 0.01)
            let raster = try #require(result.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: .zero), SIMD4(0.3, 0.2, 0.1, 0.6), tolerance: 0.025)
        }
    }

    @Test func jpeg2000KeepsTheEmbeddedGrayscaleProfile() throws {
        let profile = WorkingColorProfile.genericGray()
        let samples = Data(repeating: 123, count: 6)
        let provider = try #require(CGDataProvider(data: samples as CFData))
        let image = try #require(CGImage(width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 8,
                                        bytesPerRow: 3, space: profile.cgColorSpace, bitmapInfo: [],
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = try encodeJPEG2000(image)
        let embedded = try #require(try RasterICC.read(data, container: .jpeg2000))
        try checkOpenAndPlace(data, ext: "jp2") { result in
            #expect(result.colorMode == .grayscale)
            #expect(result.bitDepth == .eight)
            #expect(result.colorProfile.bytes == embedded)
            let raster = try #require(result.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: .zero), SIMD4(123 / 255, 123 / 255, 123 / 255, 1))
        }
    }

    // Original test patterns generated with the macOS JPEG XL codec.
    @Test func jpegXLOpensAndPlacesOrientedGray() throws {
        let bytes = "AAAADEpYTCANCocKAAAAFGZ0eXBqeGwgAAAAAGp4bCAAAABORXhpZgAAAABJSSoACAAAAAMAGgEFAAEAAAAyAAAAGwEFAAEAAAA6AAAAKAEDAAEAAAACAAAAAAAAAJAAAAABAAAAkAAAAAEAAAAAAAAkanhsY/8KCHALBMUtAQgEAQA0AEsYixUKHRbyEBEFhgQ="
        try checkOpenAndPlace(try #require(Data(base64Encoded: bytes)), ext: "jxl") { result in
            #expect(result.colorMode == .grayscale)
            #expect(result.bitDepth == .eight)
            #expect(result.size == IntSize(width: 2, height: 4))
            #expect(result.resolution == 144)
            #expect(result.colorProfile.origin == .embedded)
            let raster = try #require(result.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: .zero), SIMD4(50 / 255, 50 / 255, 50 / 255, 1))
            expectPixel(raster.pixel(atDocument: IntPoint(x: 1, y: 3)), SIMD4(40 / 255, 40 / 255, 40 / 255, 1))
        }
    }

    @Test func jpegXLOpensAndPlacesSixteenBitICCAndAlpha() throws {
        let bytes = "AAAADEpYTCANCocKAAAAFGZ0eXBqeGwgAAAAAGp4bCAAAAAJanhsbAoAAAEManhsY/8KCED8CH4A4YZhQMI8AJoqRts+iZ3XLUj7eDGHnDuh8leghEKn3aXMPcBHmM3nVEbmzswWNLMVuXoYWoNjKwSgYeHCZfmRs2YWi680+HYuVKgM/wwtW/Ebi8u6nRhiuETTzoXLNmweUCiTd87fsl65oQx36Fu4eeWmPYuWDmjwuG0Z0KRux7iwgMjAyEjQbvXt1WkYOPAL6f78+/fvDqr4A2O5cGUOgoJh4g5EmmMHtpo1QbknuG0GM0KfjG6sywpw0uvfv/OY59PiBOwL8e/fvSL//u07gl0uCKwLCBAQAIQASxiLFUIKxN08AFUdQDwPEtg/tlHKCBMOhRRR9JHEi2UA"
        try checkOpenAndPlace(try #require(Data(base64Encoded: bytes)), ext: "jxl") { result in
            #expect(result.bitDepth == .sixteen)
            #expect(result.colorProfile.bytes == WorkingColorProfile.displayP3.bytes)
            let raster = try #require(result.activeLayer?.raster)
            #expect(raster.exact16Pixel(at: .zero) == SIMD4(42019, 21007, 7119, 36017))
        }
    }

    @Test func jpegXLFloatIsPreservedOrRefusedWhenTheDecoderClipsIt() throws {
        let bytes = "AAAADEpYTCANCocKAAAAFGZ0eXBqeGwgAAAAAGp4bCAAAAAJanhsbAoAAAAuanhsY/8KCEByAEWLCAQBAGAASxiLFUL6BPpfIAKAAQAA//6leoY/9Q0A"
        do {
            try checkOpenAndPlace(try #require(Data(base64Encoded: bytes)), ext: "jxl") { result in
                #expect(result.bitDepth == .thirtyTwo)
                let raster = try #require(result.activeLayer?.raster)
                expectPixel(raster.readFloatPixels(in: IntRect(x: 0, y: 0, width: 1, height: 1))[0],
                            SIMD4(1.5, 0.123456, 0.25, 1), tolerance: 0.00001)
            }
        } catch IOError.unsupportedFormat(let reason) {
            #expect(reason.contains("JPEG XL") && reason.contains("sample precision"))
        }
    }

    @Test(arguments: ["jxl", "jp2"])
    func unreadableFileHasAnImageError(ext: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("unreadable.\(ext)")
            try Data([0, 1, 2, 3]).write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
            let destination = Document(size: IntSize(width: 1, height: 1))
            #expect(throws: IOError.self) {
                try DocumentIO.readForPlacement(from: url, into: destination, settings: .init())
            }
        }
    }

    private func makeJPEG2000() throws -> Data {
        let pixels = PixelBuffer(width: 17, height: 13, fill: RGBA(r: 0.5, g: 1 / 3, b: 1 / 6, a: 0.6))
        let image = try #require(pixels.makeCGImage(colorSpace: WorkingColorProfile.sRGB.cgColorSpace))
        return try encodeJPEG2000(image)
    }

    private func encodeJPEG2000(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, "public.jpeg-2000" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
        return data as Data
    }

    private func checkOpenAndPlace(_ data: Data, ext: String, check: (Document) throws -> Void) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("image.\(ext)")
            try data.write(to: url)
            let opened = try DocumentIO.read(from: url)
            try check(opened)
            try check(DocumentIO.readForPlacement(from: url, into: opened, settings: .init()))
        }
    }
}
