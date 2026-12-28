import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ChromaIO

@Suite struct RasterIOTests {
    @Test(arguments: [16, 32])
    func cancelledTIFFRowsDoNotRestartInImageIO(_ depth: Int) async throws {
        var fixture = Data()
        try withIOTestDirectory { directory in
            let file = directory.appendingPathComponent("cancel.tif")
            try TIFFStripWriter.write(size: IntSize(width: 2, height: 1), colors: 3, alpha: false, depth: depth,
                                      photometric: 2, profile: nil, resolution: 72, compression: .none, to: file) { emit in
                try emit(Data(count: 6 * depth / 8), true)
            }
            fixture = try Data(contentsOf: file)
        }
        let task = Task { [data = fixture] in
            withUnsafeCurrentTask { $0?.cancel() }
            try RasterIO.$maximumRasterBytes.withValue(Tile.size * Tile.size * 8) {
                _ = try RasterIO.readTransferImage(data)
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func floatImportLimitsIncludePaddedEdges() throws {
        #expect(try !RasterIO.checkFloatImport(IntSize(width: 9000, height: 7000)))
        #expect(try RasterIO.checkFloatImport(IntSize(width: 12000, height: 6000)))
        #expect(try RasterIO.checkFloatImport(IntSize(width: 16384, height: 8192)))
        for width in [16385, Int.max] {
            #expect(throws: IOError.self) { try RasterIO.checkFloatImport(IntSize(width: width, height: 8192)) }
        }
        let large = IntSize(width: 12000, height: 6000)
        #expect(throws: IOError.self) { try RasterIO.checkStorage(large, bytesPerPixel: 16, tiled: false) }
        #expect(throws: IOError.self) { try HDRRaster.checkSize(large) }
        try HDRRaster.checkSize(large, coded: true)
    }

    @Test(arguments: TIFFCompression.allCases, [true, false])
    func largeFloatTIFFKeepsExtendedSamples(_ compression: TIFFCompression, _ alpha: Bool) throws {
        let size = IntSize(width: Tile.size + 1, height: Tile.size + 2)
        let budget = 4 * Tile.size * Tile.size * 8
        try withIOTestDirectory { directory in
            let file = directory.appendingPathComponent("extended.tif")
            try TIFFStripWriter.write(size: size, colors: 3, alpha: alpha, depth: 32, photometric: 2,
                                      profile: nil, resolution: 144, compression: compression, to: file) { emit in
                for y in 0..<size.height {
                    var row = Data()
                    for x in 0..<size.width {
                        for value in [Float(x), Float(y), -0.1234567] { row.appendBE(value.bitPattern) }
                        if alpha { row.appendBE(Float(0.5).bitPattern) }
                    }
                    try emit(row, !alpha)
                }
            }
            let data = try Data(contentsOf: file)
            try RasterIO.$maximumRasterBytes.withValue(budget) {
                #expect(try Exact16TIFF.read(data) != nil)
                for doc in [try RasterIO.read(file), try RasterIO.readTransferImage(data)] {
                    #expect(doc.size == size && doc.resolution == 144 && doc.bitDepth == .thirtyTwo)
                    let raster = try #require(doc.activeLayer?.raster)
                    #expect(raster.surface.format == .rgba32f)
                    for point in [IntPoint(x: 1, y: 7), IntPoint(x: 256, y: 257)] {
                        let expected = SIMD4<Float>(Float(point.x), Float(point.y), -0.1234567, 1)
                        #expect(raster.pixel(atDocument: point) == expected * (alpha ? 0.5 : 1))
                    }
                    #expect(raster.pixel(atDocument: IntPoint(x: 0, y: size.height)) == .zero)
                }
            }
            RasterIO.$maximumRasterBytes.withValue(budget - 1) {
                #expect(throws: IOError.self) { try RasterIO.read(file) }
            }
        }
    }

    @Test func largeFrameFitsOnlyAtEightBits() throws {
        let frame = IntSize(width: 14_204, height: 10_652)
        try RasterIO.checkStorage(frame, bytesPerPixel: PixelFormat.rgba8.bytesPerPixel)
        for format in [PixelFormat.rgba16u, .rgba32f] {
            #expect(throws: IOError.self) { try RasterIO.checkStorage(frame, bytesPerPixel: format.bytesPerPixel) }
        }
    }

    @Test(arguments: [ExportFormat.png, .jpeg, .tiff, .bmp, .gif])
    func exportThenImport(format: ExportFormat) throws {
        let color = RGBA(r: 0.18, g: 0.52, b: 0.81)
        let pixels = PixelBuffer(width: 32, height: 24, fill: color)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("raster.\(format.fileExtension)")
            var options = ExportOptions()
            options.scale = 0.5
            options.quality = 1
            try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 144,
                                  format: format, options: options, to: url)
            let document = try DocumentIO.read(from: url)
            #expect(document.size == IntSize(width: 16, height: 12))
            let layer = try #require(document.activeLayer)
            #expect(layer.name == "Background")
            #expect(layer.locks == [.position])
            let raster = try #require(layer.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 4, y: 6)), color.premultiplied, tolerance: 0.035)
            if [.png, .jpeg, .tiff].contains(format) {
                #expect(abs(document.resolution - 144) < 0.1)
            }
        }
    }


    @Test func heicRoundTripWhenEncoderIsAvailable() throws {
        // A working HEIC destination also depends on the machine's HEVC encoder access.
        let pixels = PixelBuffer(width: 96, height: 72, fill: RGBA(r: 0.72, g: 0.34, b: 0.13))
        let source = try #require(pixels.makeCGImage(colorSpace: ColorProfile.sRGB.cgColorSpace))
        let data = try #require(CFDataCreateMutable(nil, 0))
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(encoder, source, nil)
        guard CGImageDestinationFinalize(encoder) else { return }

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("image.heic")
            try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72, format: .heic, options: .init(), to: url)
            let doc = try DocumentIO.read(from: url)
            #expect(doc.size == pixels.size)
            expectPixel(try #require(doc.activeLayer?.raster).pixel(atDocument: .zero), pixels.pixel(0, 0), tolerance: 0.035)
        }
    }

    @Test func webpWriterChecksImageIOSupport() throws {
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        let pixels = PixelBuffer(width: 32, height: 24, fill: .white)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("image.webp")
            if types.contains(UTType.webP.identifier) {
                try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72, format: .webp, options: .init(), to: url)
                #expect(try DocumentIO.read(from: url).size == pixels.size)
            } else {
                do {
                    try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72, format: .webp, options: .init(), to: url)
                    Issue.record("Exported WebP without a registered encoder")
                } catch IOError.unsupportedFormat(let format) {
                    #expect(format.contains("WebP"))
                }
            }
        }
    }

    @Test(arguments: [ExportFormat.png, .tiff])
    func sixteenBitAndAlpha(format: ExportFormat) throws {
        let color = RGBA(r: 0.5432, g: 0.3579, b: 0.1786, a: 0.7312)
        let pixels = PixelBuffer(width: 3, height: 2, fill: color)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("precision.\(format.fileExtension)")
            var options = ExportOptions()
            options.sixteenBit = true
            try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72,
                                  format: format, options: options, to: url)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.bitsPerComponent == 16)
            let doc = try DocumentIO.read(from: url)
            let read = try #require(doc.activeLayer?.raster)
            expectPixel(read.pixel(atDocument: .zero), pixels.pixel(0, 0), tolerance: 0.0006)
            if format == .tiff {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let tiff = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                #expect(tiff?[kCGImagePropertyTIFFCompression] as? Int == 5)
            }
        }
    }

    @Test func jpegWhiteMatte() throws {
        let pixels = PixelBuffer(width: 24, height: 24, fill: RGBA(r: 0.2, g: 0.4, b: 0.8, a: 0.25))
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("matte.jpg")
            try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72, format: .jpeg, options: .init(), to: url)
            let doc = try DocumentIO.read(from: url)
            let pixel = try #require(doc.activeLayer?.raster).pixel(atDocument: .zero)
            expectPixel(pixel, SIMD4(0.80, 0.85, 0.95, 1), tolerance: 0.025)
        }
    }

    @Test func exifOrientationRotatesPixels() throws {
        var pixels = PixelBuffer(width: 32, height: 16, fill: RGBA(r: 0, g: 0, b: 1))
        pixels.paste(PixelBuffer(width: 32, height: 8, fill: RGBA(r: 1, g: 0, b: 0)), at: .zero)
        try withIOTestDirectory { directory in
            let path = directory.appendingPathComponent("orientation.jpg")
            let image = try #require(pixels.makeCGImage(colorSpace: ColorProfile.sRGB.cgColorSpace))
            let jpeg = try #require(CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(jpeg, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
            #expect(CGImageDestinationFinalize(jpeg))
            let doc = try DocumentIO.read(from: path)
            #expect(doc.size == IntSize(width: 16, height: 32))
            let raster = try #require(doc.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 2, y: 12)), SIMD4(0, 0, 1, 1), tolerance: 0.03)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 13, y: 12)), SIMD4(1, 0, 0, 1), tolerance: 0.03)
        }
    }

    @Test(arguments: [ColorProfile.displayP3, .adobeRGB])
    func embeddedICCAndClipboard(profile: ColorProfile) throws {
        let pixels = PixelBuffer(width: 4, height: 3, fill: RGBA(r: 0.76, g: 0.42, b: 0.34, a: 1))
        let encoded = try #require(DocumentIO.encodePNG(pixels, colorProfile: profile))
        #expect(encoded.range(of: Data("iCCP".utf8)) != nil)
        try withIOTestDirectory { directory in
            let path = directory.appendingPathComponent("icc.png")
            try encoded.write(to: path)
            let doc = try DocumentIO.read(from: path)
            #expect(doc.colorProfile.digest == WorkingColorProfile.system(profile).digest)
            let raster = try #require(doc.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: .zero), pixels.pixel(0, 0))
            let converted = try #require(DocumentIO.decodeImage(data: encoded, colorProfile: .sRGB))
            #expect(abs(converted.pixel(0, 0).x - pixels.pixel(0, 0).x) > 0.02)

            var options = ExportOptions()
            options.embedColorProfile = false
            try DocumentIO.export(pixels, colorProfile: profile, resolution: 72, format: .png, options: options, to: path)
            let untagged = try Data(contentsOf: path)
            #expect(untagged.range(of: Data("iCCP".utf8)) == nil)
        }
    }
}
