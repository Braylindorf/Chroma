import ChromaCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ChromaIO

@Suite struct ScaledExportTests {
    @MainActor
    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."))
    func largeAVIFUsesTheBandSource() throws {
        let source = Rows(width: 2049, height: 1537) { _, y in
            y < 768 ? SIMD4(0.25, 0.10, 0.05, 0.5) : SIMD4(0.06, 0.20, 0.40, 0.8)
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("bands.avif")
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .avif, options: .init(), to: url)
            let doc = try DocumentIO.read(from: url)
            #expect(doc.size == source.size)
            let raster = try #require(doc.activeLayer?.raster)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 1024, y: 16)), SIMD4(0.25, 0.10, 0.05, 0.5), tolerance: 0.025)
            expectPixel(raster.pixel(atDocument: IntPoint(x: 1024, y: 1520)), SIMD4(0.06, 0.20, 0.40, 0.8), tolerance: 0.025)
        }
    }

    @Test(arguments: [ColorMode.bitmap, .lab])
    func rgbExportsTagCarrier(_ mode: ColorMode) throws {
        let profile = WorkingColorProfile.displayP3
        let source = Rows(width: 8, height: 8) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        var document = Document(size: source.size, workingProfile: profile)
        document.colorMode = mode
        document.bitDepth = mode == .bitmap ? .one : .eight

        try withIOTestDirectory { directory in
            let format: ExportFormat = mode == .bitmap ? .bmp : .gif
            let url = directory.appendingPathComponent("carrier.\(format.fileExtension)")
            try DocumentIO.export(document: document, composite: source, format: format, options: .init(), to: url)
            let container: RasterICC.Container = mode == .bitmap ? .bitmap : .gif
            #expect(try RasterICC.read(Data(contentsOf: url), container: container) == profile.bytes)
            #expect(try DocumentIO.read(from: url).colorProfile.bytes == profile.bytes)
        }
    }

    @Test(arguments: [WorkingColorProfile.Origin.assigned, .assumed])
    func legacyGrayPNGTagsGray(origin: WorkingColorProfile.Origin) throws {
        let source = Rows(width: 8, height: 8) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        var document = Document(size: source.size, workingProfile: .system(.displayP3, origin: origin))
        document.colorMode = .grayscale
        document.bitDepth = .thirtyTwo

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("gray.png")
            try DocumentIO.export(document: document, composite: source, format: .png, options: .init(), to: url)
            let bytes = try #require(try RasterICC.read(Data(contentsOf: url), container: .png))
            if origin == .assumed {
                #expect(bytes == WorkingColorProfile.genericGray().bytes)
            } else {
                let profile = try WorkingColorProfile(bytes: bytes, origin: .embedded)
                #expect(profile.icc.toneCurves["kTRC"] == document.colorProfile.icc.toneCurves["rTRC"])
            }
            #expect(try DocumentIO.read(from: url).colorMode == .grayscale)
        }
    }

    @Test func scaledTIFFKeepsExtendedFloat32Samples() throws {
        let sample = SIMD4<Float>(-0.25, 0.123_456_78, 70_000, 1)
        let source = Rows(width: 9, height: 6) { _, _ in sample }
        var options = ExportOptions()
        options.scale = 4
        let document = Document(size: source.size, workingProfile: .sRGB, pixelFormat: .rgba32f)

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("extended.tiff")
            try DocumentIO.export(document: document, composite: source, format: .tiff, options: options, to: url)
            let decoded = try DocumentIO.read(from: url)
            #expect(decoded.size == IntSize(width: 36, height: 24))
            let raster = try #require(decoded.layers.first?.raster)
            let pixel = raster.readFloatPixels(in: IntRect(x: 35, y: 23, width: 1, height: 1))[0]
            #expect(abs(pixel.x - sample.x) < 0.000_000_1)
            #expect(abs(pixel.y - sample.y) < 0.000_000_1)
            #expect(abs(pixel.z - sample.z) < 0.02)
        }
    }

    @Test(arguments: [ExportFormat.png, .jpeg, .tiff, .gif, .bmp, .heic])
    func containerKeepsExactProfile(_ format: ExportFormat) throws {
        let source = Rows(width: 64, height: 64) { _, _ in SIMD4(0.8, 0.3, 0.2, 1) }
        let profile = WorkingColorProfile.displayP3
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("tagged.\(format.fileExtension)")
            for embed in [true, false] {
                var options = ExportOptions()
                options.embedColorProfile = embed
                try DocumentIO.export(source, workingProfile: profile, resolution: 72, format: format, options: options, to: url)
                let type = try #require(UTType(filenameExtension: format.fileExtension))
                let bytes = try Data(contentsOf: url)
                #expect(try RasterICC.read(bytes, container: .init(type.identifier)) == (embed ? profile.bytes : nil))
                if format == .bmp, embed {
                    #expect(Self.little(bytes, 14) == 124)
                    #expect(Self.little(bytes, 70) == 0x4d424544)
                    #expect(Self.little(bytes, 2) == bytes.count)
                    let start = 14 + Self.little(bytes, 126)
                    let count = Self.little(bytes, 130)
                    try #require(start >= 138 && start + count <= bytes.count)
                    #expect(bytes[start..<start + count].elementsEqual(profile.bytes))
                }
                if format == .gif {
                    let signature = Data("ICCRGBG1012".utf8)
                    let block = bytes.range(of: signature)
                    #expect((block != nil) == embed)
                    if let block {
                        #expect(bytes.prefix(6) == Data("GIF89a".utf8))
                        var offset = block.upperBound
                        var exact = Data()
                        while offset < bytes.count {
                            let count = Int(bytes[offset])
                            offset += 1
                            if count == 0 { break }
                            try #require(offset + count <= bytes.count)
                            exact.append(contentsOf: bytes[offset..<offset + count])
                            offset += count
                        }
                        #expect(exact == profile.bytes)
                    }
                }
                if embed {
                    let result = try DocumentIO.read(from: url)
                    #expect(result.colorProfile.bytes == profile.bytes)
                    if format == .gif || format == .bmp {
                        let raster = try #require(result.layers.first?.raster)
                        let pixel = raster.read(documentRect: IntRect(x: 0, y: 0, width: 1, height: 1)).pixel(0, 0)
                        #expect(abs(pixel.x - 0.8) < 1 / 255)
                        #expect(abs(pixel.y - 0.3) < 1 / 255)
                        #expect(abs(pixel.z - 0.2) < 1 / 255)
                    }
                }
            }
        }
    }

    @Test(arguments: [
        "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoDAAIAAUAmJaACdLoB+AADsAD+694v/PzO7cX9Vv/uyf7ZP9sn/xgAAAA=",
        "UklGRh4AAABXRUJQVlA4TBEAAAAvAkAAEAdQoHJ3ooCBiOh/AAA=",
    ])
    func webPAddsExtendedHeaderAndReopens(_ base64: String) throws {
        // Single-image lossy RGB and lossless RGBA fixtures, each with a basic RIFF header.
        let basic = try #require(Data(base64Encoded: base64))
        let original = WorkingColorProfile.displayP3.bytes
        let tagged = try RasterICCExport.exact(original, in: basic, container: .webp)
        try #require(tagged.count > 38)
        #expect(tagged[12..<16].elementsEqual("VP8X".utf8))
        #expect(tagged[20] & 0x20 != 0)
        #expect((tagged[20] & 0x10 != 0) == (basic[15] == UInt8(ascii: "L")))
        #expect(tagged[24..<30].elementsEqual([2, 0, 0, 1, 0, 0]))
        #expect(tagged[30..<34].elementsEqual("ICCP".utf8))
        #expect(Self.little(tagged, 4) == tagged.count - 8)
        let length = Self.little(tagged, 34)
        try #require(38 + length <= tagged.count)
        #expect(tagged[38..<38 + length].elementsEqual(original))
        #expect(tagged[(38 + length + length % 2)...].elementsEqual(basic[12...]))

        let replacement = WorkingColorProfile.adobeRGB
        let replaced = try RasterICCExport.exact(replacement.bytes, in: tagged, container: .webp)
        let untagged = try RasterICCExport.exact(nil, in: replaced, container: .webp)
        #expect(untagged[20] & 0x20 == 0)
        #expect(untagged[30...].elementsEqual(basic[12...]))
        #expect(try RasterICC.read(untagged, container: .webp) == nil)

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("profile.webp")
            try replaced.write(to: url)
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.colorProfile.bytes == replacement.bytes)
            #expect(reopened.size == IntSize(width: 3, height: 2))
        }
    }

    @Test func onePercentAveragesEveryPixelIntoOnePixel() throws {
        let source = Rows(width: 99, height: 101) { x, y in
            x == 98 || y == 100 ? SIMD4(0.25, 0, 0, 0.25) : SIMD4(0, 0, 1, 1)
        }
        var options = ExportOptions()
        options.scale = 0.01
        let document = Document(size: source.size, workingProfile: .sRGB, pixelFormat: .rgba32f)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("one.tiff")
            try DocumentIO.export(document: document, composite: source, format: .tiff, options: options, to: url)
            let decoded = try DocumentIO.read(from: url)
            #expect(decoded.size == IntSize(width: 1, height: 1))
            let raster = try #require(decoded.layers.first?.raster)
            let pixel = raster.readFloatPixels(in: decoded.bounds)[0]
            let red = Float(199) / 9999 / 4
            let blue = Float(9800) / 9999
            #expect(abs(pixel.x - red) < 0.000_000_1)
            #expect(abs(pixel.z - blue) < 0.000_000_1)
            #expect(abs(pixel.w - (red + blue)) < 0.000_000_1)
        }
    }

    @Test func enlargedAlphaEdgeKeepsStraightColor() throws {
        let source = Rows(width: 8, height: 4) { x, _ in
            x < 4 ? .zero : SIMD4(0.72, 0.25, 0.06, 1)
        }
        var options = ExportOptions()
        options.scale = 4
        options.sixteenBit = true
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("edge.png")
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .png, options: options, to: url)
            let result = try DocumentIO.read(from: url)
            let raster = try #require(result.layers.first?.raster)
            #expect(result.size == IntSize(width: 32, height: 16))
            #expect(raster.exact16Pixel(at: .zero) == .zero)
            let edge = try #require(raster.exact16Pixel(at: IntPoint(x: 15, y: 15)))
            #expect(edge.w > 0 && edge.w < 65535)
            #expect(abs(Int(edge.x) - 47185) <= 1)
            #expect(abs(Int(edge.y) - 16384) <= 1)
            #expect(abs(Int(edge.z) - 3932) <= 1)
            #expect(raster.exact16Pixel(at: IntPoint(x: 31, y: 15))?.w == 65535)
        }
    }

    @Test func enlargedEdgeOnWhiteKeepsTheOpaqueColor() throws {
        let source = Rows(width: 8, height: 4) { x, _ in
            x < 4 ? .zero : SIMD4(0.72, 0.25, 0.06, 1)
        }
        var options = ExportOptions()
        options.scale = 4
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("edge.bmp")
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .bmp, options: options, to: url)
            let raster = try #require(DocumentIO.read(from: url).layers.first?.raster)
            // Cubic interpolation overshoots full coverage just inside the opaque side.
            for x in 18..<32 {
                let inside = raster.pixel(atDocument: IntPoint(x: x, y: 15)) * 255
                #expect(abs(inside.x - 184) <= 1)
                #expect(abs(inside.y - 64) <= 1)
                #expect(abs(inside.z - 15) <= 1)
                #expect(inside.w == 255)
            }
        }
    }

    @Test func thinCanvasWritesBeforeReadingWholeSource() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("thin.tiff")
            var wroteFirstStrip = false
            let height = 300_000
            let source = Rows(width: 3, height: height) { x, y in
                if x == 0, y == height / 10,
                   let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]),
                   let temporary = entries.first(where: { $0.lastPathComponent.hasPrefix(".chroma-save-") }),
                   let values = try? temporary.resourceValues(forKeys: [.fileSizeKey]) {
                    wroteFirstStrip = (values.fileSize ?? 0) > 8
                }
                return SIMD4(Float(y & 1), 0, 0, 1)
            }
            var options = ExportOptions()
            options.scale = 0.01
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .tiff, options: options, to: url)
            #expect(wroteFirstStrip)
            let result = try DocumentIO.read(from: url)
            #expect(result.size == IntSize(width: 1, height: 3000))
            let raster = try #require(result.layers.first?.raster)
            let pixel = raster.read(documentRect: IntRect(x: 0, y: 2999, width: 1, height: 1)).pixel(0, 0)
            #expect(abs(pixel.x - 0.5) < 1 / 255)
        }
    }

    @Test func cancelledScaleKeepsDestinationAndRemovesTemporaryFile() async throws {
        try await Task.detached {
            let source = Rows(width: 32, height: 900) { _, y in
                if y == 400 { withUnsafeCurrentTask { $0?.cancel() } }
                return SIMD4(0.2, 0.4, 0.8, 1)
            }
            var options = ExportOptions()
            options.scale = 0.5
            try withIOTestDirectory { directory in
                let destination = directory.appendingPathComponent("export.tiff")
                let previous = Data("previous export".utf8)
                try previous.write(to: destination)
                #expect(throws: IOError.self) {
                    try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72,
                                          format: .tiff, options: options, to: destination)
                }
                #expect(Task.isCancelled)
                #expect(try Data(contentsOf: destination) == previous)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["export.tiff"])
            }
        }.value
    }

    private static func little(_ bytes: Data, _ offset: Int) -> Int {
        bytes[offset..<offset + 4].reversed().reduce(0) { ($0 << 8) | Int($1) }
    }

}

private final class Rows: CompositeBandSource {
    let size: IntSize
    let pixel: (Int, Int) -> SIMD4<Float>

    init(width: Int, height: Int, pixel: @escaping (Int, Int) -> SIMD4<Float>) {
        size = IntSize(width: width, height: height)
        self.pixel = pixel
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        let pixels = (0..<size.width).map { pixel($0, row) }
        try pixels.withUnsafeBytes { bytes in
            var band = CompositeBand(rows: row..<row + 1, bytesPerRow: bytes.count, pixels: bytes)
            band.format = .rgba32f
            try consume(band)
        }
    }
}
