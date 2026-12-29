import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite struct TIFFCompressionTests {
    final class Bands: CompositeBandSource {
        let size: IntSize
        let pixels: [[SIMD4<Float>]]
        var reads: [Int] = []

        init(width: Int, rows: [[SIMD4<Float>]]) {
            size = IntSize(width: width, height: rows.count)
            pixels = rows
        }

        func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
            try #require(row == reads.count)
            reads.append(row)
            try pixels[row].withUnsafeBytes {
                var band = CompositeBand(rows: row..<(row + 1), bytesPerRow: $0.count, pixels: $0)
                band.format = .rgba32f
                try consume(band)
            }
        }
    }

    private func tiffTag(_ tag: Int, in data: Data) throws -> Int? {
        let directory = try TIFFDirectory(data)
        return directory.fields.first { RasterICC.number(data, $0, 2, little: directory.little) == tag }.map {
            let width = RasterICC.number(data, $0 + 2, 2, little: directory.little) == 3 ? 2 : 4
            return RasterICC.number(data, $0 + 4 + directory.width, width, little: directory.little)
        }
    }

    private func image(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary))
    }

    private func words(_ image: CGImage, channels: Int) throws -> [UInt16] {
        #expect(image.bitsPerComponent == 16)
        let fields = image.bitsPerPixel / 16
        try #require(fields == channels || (fields == channels + 1 && channels == 3))
        let data = try #require(image.dataProvider?.data as Data?)
        let big = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Big
        return data.withUnsafeBytes { raw in
            (0..<image.height).flatMap { y in
                (0..<(image.width * channels)).map { i in
                    let offset = y * image.bytesPerRow + (i / channels * fields + i % channels) * 2
                    let word = raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                    return big ? UInt16(bigEndian: word) : UInt16(littleEndian: word)
                }
            }
        }
    }

    @Test(arguments: TIFFCompression.allCases, [false, true])
    func exactNativeRGBAndGray(compression: TIFFCompression, gray: Bool) throws {
        let profile: WorkingColorProfile = gray ? .genericGray() : .adobeRGB
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("exact.tiff")
            let cases = [(1, 1, false), (257, 65, true)]
            for (width, height, translucent) in cases {
                let size = IntSize(width: width, height: height)
                func sample(_ p: IntPoint) -> SIMD4<UInt16> {
                    let i = UInt64(p.y * width + p.x)
                    var noise = (i &+ 1) &* 0x9e3779b97f4a7c15
                    noise = (noise ^ (noise >> 30)) &* 0xbf58476d1ce4e5b9
                    let a: UInt16 = translucent && p.x == width - 1 && p.y == height - 1 ? 65534 : .max
                    let r = UInt16(truncatingIfNeeded: noise)
                    return SIMD4(r, gray ? r : UInt16(truncatingIfNeeded: noise >> 16),
                                 gray ? r : UInt16(truncatingIfNeeded: noise >> 32), a)
                }
                var raster = RasterContent(format: .rgba16u)
                raster.editExact16(in: IntRect(size: size)) { p, _ in sample(p) }
                var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba16u,
                                        layers: [Layer(name: "Pixels", content: .pixels(raster))])
                if gray { document.colorMode = .grayscale }
                var options = ExportOptions()
                options.tiffCompression = compression
                try DocumentIO.exportExact16(document, format: .tiff, options: options, to: url)
                let data = try Data(contentsOf: url)
                #expect(try tiffTag(259, in: data) == Int(compression.tag))
                #expect(try tiffTag(317, in: data) == (compression == .none ? nil : 2))
                #expect(try tiffTag(338, in: data) == (translucent ? 2 : nil))
                #expect(try RasterICC.read(data, container: .tiff) == profile.bytes)
                let loaded = try #require(try Exact16TIFF.read(data))
                #expect(loaded.colorProfile.bytes == profile.bytes)
                let opened = try #require(loaded.activeLayer?.raster)
                let points = (0..<width * height).map { IntPoint(x: $0 % width, y: $0 / width) }
                #expect(points.first { opened.exact16Pixel(at: $0) != sample($0) } == nil)
                let channels = (gray ? 1 : 3) + (translucent ? 1 : 0)
                let expected = points.flatMap { p -> [UInt16] in
                    let v = sample(p)
                    var words = gray ? [v.x] : [v.x, v.y, v.z]
                    if translucent { words.append(v.w) }
                    return words
                }
                #expect(try words(image(url), channels: channels) == expected)
            }
        }
    }

    @Test(arguments: TIFFCompression.allCases, [false, true])
    func streamingOpaqueAndLateCoverage(compression: TIFFCompression, transparent: Bool) throws {
        let width = 9, height = 65
        let opacity = transparent ? Float(65534) / 65535 : 1
        let color = SIMD3<Float>(0.125, 0.25, 0.5)
        let rows = (0..<height).map { y in
            (0..<width).map { x -> SIMD4<Float> in
                let a = x == width - 1 && y == height - 1 ? opacity : 1
                return SIMD4(color.x * a, color.y * a, color.z * a, a)
            }
        }
        try withIOTestDirectory { folder in
            for format in [ExportFormat.tiff, .png] {
                let source = Bands(width: width, rows: rows)
                let url = folder.appendingPathComponent("rows.\(format.fileExtension)")
                var options = ExportOptions()
                options.sixteenBit = true
                options.tiffCompression = compression
                try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: format, options: options, to: url)
                #expect(source.reads == Array(0..<height))
                let data = try Data(contentsOf: url)
                if format == .png { #expect(data[25] == (transparent ? 6 : 2)) }
                else { #expect(try tiffTag(338, in: data) == (transparent ? 2 : nil)) }
                let document = try DocumentIO.read(from: url)
                let raster = try #require(document.activeLayer?.raster)
                var samples: [SIMD4<UInt16>?] = []
                var expected: [SIMD4<UInt16>?] = []
                for y in 0..<height {
                    for x in 0..<width {
                        samples.append(raster.exact16Pixel(at: IntPoint(x: x, y: y)))
                        expected.append(SIMD4(8192, 16384, 32768, x == width - 1 && y == height - 1 && transparent ? 65534 : 65535))
                    }
                }
                #expect(samples == expected)
            }
        }
    }

    @Test(arguments: [TIFFCompression.lzw, .zip])
    func compressedStripsStayInOrderAcrossLateAlpha(compression: TIFFCompression) throws {
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("late.tiff")
            // After the first strip and a full batch, reveal alpha with a strip still queued.
            let width = 17, height = (ParallelIO.workers + 2) * 64 + 3
            var pixels = Data()
            for i in 0..<(width * height) {
                pixels.appendBE(UInt16(truncatingIfNeeded: i * 23))
                pixels.appendBE(i == width * height - 1 ? UInt16(19) : .max)
            }
            try TIFFStripWriter.write(size: .init(width: width, height: height), colors: 1, alpha: nil, depth: 16,
                                      photometric: 1, profile: nil, resolution: 72, compression: compression, to: url) { emit in
                try emit(pixels.dropLast(width * 4), true)
                try emit(pixels.suffix(width * 4), false)
            }
            var encoded = Data()
            let stripBytes = width * 4 * 64
            for start in stride(from: 0, to: pixels.count, by: stripBytes) {
                var strip = Data(pixels[start..<min(start + stripBytes, pixels.count)])
                TIFFCompression.horizontal(&strip, width: width, channels: 2, depth: 16, undo: false)
                encoded.append(try compression.encode(strip))
            }
            let output = try Data(contentsOf: url)
            #expect(try tiffTag(338, in: output) == 2)
            #expect(output.dropFirst(8).prefix(encoded.count) == encoded)
        }
    }

    @Test(arguments: TIFFCompression.allCases)
    func oversizedTIFFIsRefusedBeforePixels(compression: TIFFCompression) throws {
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("huge.tiff")
            let previous = Data("previous".utf8)
            try previous.write(to: url)
            // The writer can reject a synthetic large raster without rendering or allocating it.
            do {
                try TIFFStripWriter.write(size: IntSize(width: 100_000, height: 100_000), colors: 3,
                                          alpha: false, depth: 16, photometric: 2, profile: nil, resolution: 72,
                                          compression: compression, to: url) { _ in
                    Issue.record("TIFF preflight must precede production of pixels")
                }
                Issue.record("Accepted an oversized TIFF")
            } catch {
                #expect(error.localizedDescription.contains("4 GiB"))
            }
            #expect(try Data(contentsOf: url) == previous)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [url.lastPathComponent])
        }
    }

    @Test(arguments: [TIFFCompression.lzw, .zip])
    func corruptAndTruncatedStripsFail(compression: TIFFCompression) throws {
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("broken.tiff")
            let size = IntSize(width: 17, height: 1)
            let source = Bands(width: size.width, rows: [[SIMD4<Float>](repeating: SIMD4(0.25, 0.5, 0.75, 1), count: size.width)])
            var options = ExportOptions()
            options.sixteenBit = true
            options.tiffCompression = compression
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .tiff, options: options, to: url)
            let file = try Data(contentsOf: url)
            let start = try #require(try tiffTag(273, in: file))
            let length = try #require(try tiffTag(279, in: file))
            var invalid = file
            invalid[start] = 0
            try invalid.write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
            let directory = try TIFFDirectory(file)
            let lengthField = try #require(directory.fields.first { RasterICC.number(file, $0, 2) == 279 })
            var shorter = Data()
            shorter.appendBE(UInt32(length - 2))
            invalid = file
            invalid.replaceSubrange((lengthField + 8)..<(lengthField + 12), with: shorter)
            try invalid.write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
        }
    }

    /// Other writers pad their strips, and some leave out the code that ends one.
    @Test(arguments: TIFFCompression.allCases)
    func fullBlocksIgnoreWhatFollowsThem(compression: TIFFCompression) throws {
        let pixels = Data((0..<600).map { UInt8(truncatingIfNeeded: $0 * $0 / 7) })
        let block = try compression.encode(pixels)
        let tag = Int(compression.tag)
        #expect(try TIFFCompression.decode(block + Data([0, 0, 7]), tag: tag, size: pixels.count) == pixels)
        #expect(throws: IOError.self) { try TIFFCompression.decode(block, tag: tag, size: pixels.count + 1) }
        #expect(throws: IOError.self) { try TIFFCompression.decode(block.prefix(block.count / 2), tag: tag, size: pixels.count) }
        if compression == .lzw { #expect(try TIFFCompression.decode(block.dropLast(), tag: tag, size: pixels.count) == pixels) }
    }

    /// ImageIO opens a file whose tags the row reader refuses.
    @Test func unusualTagsStillOpen() throws {
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("odd.tiff")
            let source = Bands(width: 4, rows: [[SIMD4<Float>](repeating: SIMD4(0.25, 0.5, 0.75, 1), count: 4)])
            var options = ExportOptions()
            options.sixteenBit = true
            try DocumentIO.export(source, workingProfile: .sRGB, resolution: 72, format: .tiff, options: options, to: url)
            var file = try Data(contentsOf: url)
            let directory = try TIFFDirectory(file)
            // Orientation as a byte.
            let field = try #require(directory.fields.first { RasterICC.number(file, $0, 2) == 274 })
            file.replaceSubrange((field + 2)..<(field + 12), with: [0, 1, 0, 0, 0, 1, 1, 0, 0, 0])
            try file.write(to: url)
            #expect(throws: IOError.self) { try Exact16TIFF.read(file) }
            let document = try DocumentIO.read(from: url)
            #expect(document.size == IntSize(width: 4, height: 1))
            #expect(document.bitDepth == .sixteen)
        }
    }

    enum CompositeCase: CaseIterable {
        case bitmap, rgb8, gray8, rgb32, gray32, lab8, lab16

        var mode: ColorMode {
            switch self {
            case .bitmap: .bitmap
            case .rgb8, .rgb32: .rgb
            case .gray8, .gray32: .grayscale
            case .lab8, .lab16: .lab
            }
        }

        var depth: BitDepth {
            switch self {
            case .bitmap: .one
            case .rgb8, .gray8, .lab8: .eight
            case .lab16: .sixteen
            case .rgb32, .gray32: .thirtyTwo
            }
        }
    }

    @Test(arguments: TIFFCompression.allCases, CompositeCase.allCases)
    func compositeModes(compression: TIFFCompression, layout: CompositeCase) throws {
        let mode = layout.mode, depth = layout.depth
        let profile: WorkingColorProfile = layout == .gray8 ? .genericGray() : .sRGB
        let size = IntSize(width: 9, height: 3)
        let gray = mode == .grayscale || mode == .bitmap
        try withIOTestDirectory { folder in
            for opaque in [false, true] {
                let rows = (0..<size.height).map { y in
                    (0..<size.width).map { x -> SIMD4<Float> in
                        let a: Float = opaque || x != size.width - 1 ? 1 : 0.5
                        let r: Float = depth == .thirtyTwo ? (Float(x - 3) / 4) : Float(x + y) / 12
                        return SIMD4(r * a, (gray ? r : 0.25) * a, (gray ? r : 0.5) * a, a)
                    }
                }
                let source = Bands(width: size.width, rows: rows)
                let reference = Bands(width: size.width, rows: rows)
                let baseline = folder.appendingPathComponent("raw.tiff")
                let destination = folder.appendingPathComponent("encoded.tiff")
                var options = ExportOptions()
                options.tiffCompression = .none
                try RasterIO.write(reference, profile: profile, resolution: 240, format: .tiff, options: options,
                                   documentMode: mode, bitDepth: depth, to: baseline)
                options.tiffCompression = compression
                try RasterIO.write(source, profile: profile, resolution: 240, format: .tiff, options: options,
                                   documentMode: mode, bitDepth: depth, to: destination)
                let file = try Data(contentsOf: destination)
                let raw = try Data(contentsOf: baseline)
                #expect(try tiffTag(259, in: file) == Int(compression.tag))
                #expect(try tiffTag(338, in: file) == (opaque || mode == .bitmap ? nil : 2))
                let predicted = compression != .none && [.eight, .sixteen].contains(depth)
                #expect(try tiffTag(317, in: file) == (predicted ? 2 : nil))
                let expectedICC = try RasterICC.read(raw, container: .tiff)
                #expect(expectedICC != nil)
                let icc = try RasterICC.read(file, container: .tiff)
                if mode == .lab {
                    #expect(try sameGeneratedLabProfile(#require(icc), #require(expectedICC)))
                } else {
                    #expect(icc == expectedICC)
                }
                let image = try image(destination), referenceImage = try self.image(baseline)
                #expect(image.bitsPerComponent == referenceImage.bitsPerComponent)
                #expect(image.dataProvider?.data as Data? == referenceImage.dataProvider?.data as Data?)
                let reopened = try DocumentIO.read(from: destination)
                let expected = try DocumentIO.read(from: baseline)
                #expect(reopened.size == size)
                #expect(reopened.colorMode == mode)
                #expect(reopened.bitDepth == depth)
                let a = try #require(reopened.activeLayer?.raster)
                let b = try #require(expected.activeLayer?.raster)
                for y in 0..<size.height {
                    for x in 0..<size.width {
                        let p = IntPoint(x: x, y: y)
                        #expect(a.pixel(atDocument: p) == b.pixel(atDocument: p))
                        #expect(a.exact16Pixel(at: p) == b.exact16Pixel(at: p))
                    }
                }
            }
        }
    }

    @Test(arguments: TIFFCompression.allCases, CMYKFormat.allCases)
    func nativeCMYK(compression: TIFFCompression, format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        let size = IntSize(width: 9, height: 65)
        let maximum = format.maximum
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("cmyk.tiff")
            for opaque in [false, true] {
                func sample(_ p: IntPoint) -> CMYKSample {
                    let v = UInt16((p.x * 13 + p.y * 19) % Int(maximum))
                    let alpha = !opaque && p.x == size.width - 1 && p.y == size.height - 1 ? maximum - 1 : maximum
                    return CMYKSample(ink: SIMD4(v, maximum - v, 1, maximum), alpha: alpha)
                }
                var document = Document(size: size, inkFormat: format, profile: profile)
                let id = try #require(document.activeLayerID)
                document.updateLayer(id) { layer in
                    layer.withInks { raster in raster.edit(IntRect(size: size)) { p, _ in sample(p) } }
                }
                var options = ExportOptions()
                options.tiffCompression = compression
                try DocumentIO.exportInks(document, format: .tiff, options: options, to: url)
                let data = try Data(contentsOf: url)
                #expect(try tiffTag(259, in: data) == Int(compression.tag))
                #expect(try tiffTag(338, in: data) == (opaque ? nil : 2))
                #expect(try TIFFProfile.read(data) == profile.bytes)
                let actual = try DocumentIO.read(from: url)
                #expect(actual.cmykProfile?.bytes == profile.bytes)
                let raster = try #require(actual.activeLayer?.inkRaster)
                #expect((0..<size.width * size.height).first { i in
                    let point = IntPoint(x: i % size.width, y: i / size.width)
                    return raster.sample(at: point) != sample(point)
                } == nil)
                #expect(try image(url).colorSpace?.model == .cmyk)
            }
        }
    }

    @Test func externalImageIOLZWOpensExactly() throws {
        let size = IntSize(width: 257, height: 65)
        let values = (0..<(size.width * size.height * 3)).map { UInt16(truncatingIfNeeded: $0 * 3571) }
        let bytes = values.withUnsafeBytes { Data($0) }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let profile = WorkingColorProfile.displayP3
        let image = try #require(CGImage(width: size.width, height: size.height, bitsPerComponent: 16,
                                         bitsPerPixel: 48, bytesPerRow: size.width * 6, space: profile.cgColorSpace,
                                         bitmapInfo: .byteOrder16Little, provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("imageio.tiff")
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFCompression: 5,
            ]] as CFDictionary)
            try #require(CGImageDestinationFinalize(destination))
            let bytes = try Data(contentsOf: url)
            #expect(try tiffTag(259, in: bytes) == 5)
            let document = try #require(try Exact16TIFF.read(bytes))
            let raster = try #require(document.activeLayer?.raster)
            #expect((0..<(size.width * size.height)).first { i in
                raster.exact16Pixel(at: IntPoint(x: i % size.width, y: i / size.width))
                    != SIMD4(values[i * 3], values[i * 3 + 1], values[i * 3 + 2], .max)
            } == nil)
        }
    }

    @Test(arguments: [false, true], TIFFCompression.allCases)
    func bigTIFFUsesLong8Offsets(tiled: Bool, compression: TIFFCompression) throws {
        let values: [UInt16] = [1, 257, 65534, 65535, 12345, 32769]
        var data = Data([0x4d, 0x4d, 0, 43, 0, 8, 0, 0])
        let bodyCount = tiled ? 16 * 16 * 6 : 12
        var pixels = Data()
        for value in values { pixels.appendBE(value) }
        pixels.append(Data(count: bodyCount - 12))
        if compression != .none {
            TIFFCompression.horizontal(&pixels, width: tiled ? 16 : 2, channels: 3, depth: 16, undo: false)
        }
        let body = try compression.encode(pixels)
        let padding = (8 - body.count % 8) % 8
        data.appendBE(UInt64(16 + body.count + padding))
        data.append(body)
        data.append(Data(count: padding))
        var fields: [(UInt16, UInt16, UInt64, UInt64)] = [
            (256, 4, 1, 2 << 32), (257, 4, 1, 1 << 32), (258, 3, 3, 16 << 48 | 16 << 32 | 16 << 16),
            (259, 3, 1, UInt64(compression.tag) << 48), (262, 3, 1, 2 << 48), (277, 3, 1, 3 << 48),
        ]
        if compression != .none { fields.append((317, 3, 1, 2 << 48)) }
        if tiled {
            fields += [(322, 4, 1, 16 << 32), (323, 4, 1, 16 << 32),
                       (324, 16, 1, 16), (325, 16, 1, UInt64(body.count))]
        } else {
            fields += [(273, 16, 1, 16), (278, 4, 1, 1 << 32), (279, 16, 1, UInt64(body.count))]
        }
        data.appendBE(UInt64(fields.count))
        for (tag, type, count, value) in fields.sorted(by: { $0.0 < $1.0 }) {
            data.appendBE(tag)
            data.appendBE(type)
            data.appendBE(count)
            data.appendBE(value)
        }
        data.appendBE(UInt64(0))
        try withIOTestDirectory { folder in
            let url = folder.appendingPathComponent("long8.tiff")
            try data.write(to: url)
            let document = try DocumentIO.read(from: url)
            #expect(document.size == IntSize(width: 2, height: 1))
            let raster = try #require(document.activeLayer?.raster)
            #expect(raster.exact16Pixel(at: .zero) == SIMD4(1, 257, 65534, .max))
            #expect(raster.exact16Pixel(at: IntPoint(x: 1, y: 0)) == SIMD4(65535, 12345, 32769, .max))
            if !tiled || compression == .none { #expect(try words(image(url), channels: 3) == values) }
        }
    }
}
