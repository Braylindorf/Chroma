import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import zlib

@Suite struct Exact16ExportTests {
    @Test(arguments: [0.71, 1, 1.42], [ExportFormat.png, .tiff])
    func recompositedAndScaledExportsMatchIndependentWords(scale: Double, format: ExportFormat) throws {
        let document = Self.fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.scale = scale
        options.sixteenBit = true
        try DocumentActions.exportDocument(document, format: format, options: options, to: url)
        let size = IntSize(width: Int((Double(document.size.width) * scale).rounded()),
                           height: Int((Double(document.size.height) * scale).rounded()))
        let actual = try format == .png ? Self.decodePNG(url, size: size) : Self.decodeTIFF(url, size: size)
        let layers = document.layers
        let width = document.size.width, height = document.size.height
        for row in 0..<size.height {
            for col in 0..<size.width {
                let xTaps = Self.referenceTaps(col, source: width, output: size.width)
                let yTaps = Self.referenceTaps(row, source: height, output: size.height)
                var value = SIMD4<Double>.zero
                for (y, wy) in yTaps {
                    for (x, wx) in xTaps {
                        value += Self.composite(layers, at: IntPoint(x: x, y: y)) * (wx * wy)
                    }
                }
                let expected = Self.encoded(value)
                for c in 0..<4 {
                    #expect(abs(Int(actual[row * size.width + col][c]) - Int(expected[c])) <= 1, "(\(col), \(row)), channel \(c)")
                }
            }
        }
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func pngExportsRetainTheShadowOutsideAMask(depth: BitDepth) throws {
        let size = IntSize(width: 32, height: 24)
        var layer = Layer(name: "Fill", content: .solidColor(.white))
        layer.mask = LayerMask(size: IntSize(width: 8, height: 8), fill: 255, origin: IntPoint(x: 8, y: 8))
        layer.mask?.defaultValue = 0
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.size = 0
        shadow.distance = 6
        shadow.angle = 180
        shadow.opacity = 1
        shadow.useGlobalLight = false
        style.dropShadow = shadow
        layer.style = style
        var document = Document(size: size, layers: [layer])
        document.convertColorMode(to: .rgb, depth: depth)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = depth == .sixteen
        try DocumentActions.exportDocument(document, format: .png, options: options, to: url)
        let pixels = try #require(PixelBuffer(cgImage: Self.image(url), colorSpace: ColorProfile.sRGB.cgColorSpace))
        #expect(pixels.pixel(20, 12) == RGBA.black.premultiplied)
        #expect(pixels.pixel(22, 12) == .zero)
    }

    @MainActor @Test(arguments: [ColorMode.rgb, .lab], [false, true])
    func sliceAndArtboardPNGsUseTheScopedFloat32Composite(mode: ColorMode, artboard: Bool) throws {
        var document = Self.fixture()
        document.colorMode = mode
        let inputs = document.layers
        let area = IntRect(x: 4, y: 2, width: 10, height: 61)
        if artboard {
            let board = Layer.artboard("Board", Artboard(rect: area, background: .transparent), children: inputs)
            document.layers = [board, Layer(name: "Outside the board", content: .solidColor(.white))]
        } else {
            document.slices = [Slice(rect: area, name: "Crop")]
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let batch: SliceExport.Batch = artboard ? .artboards : .slices
        #expect(batch.unavailableReason(in: document) == nil)
        let jpeg = try #require(try batch.write(document, baseName: "Exact", format: .jpeg, to: directory).first)
        let image = try Self.image(jpeg)
        #expect(image.width == area.width && image.height == area.height)
        #expect(image.bitsPerComponent == 8)
        let files = try batch.write(document, baseName: "Exact", format: .png, to: directory)
        let url = try #require(files.first)
        #expect(files.count == 1)
        let pixels = try Self.decodePNG(url, size: area.size)
        for y in 0..<area.height {
            for x in 0..<area.width {
                let expected = Self.encoded(Self.composite(inputs, at: .init(x: area.x + x, y: area.y + y)))
                let actual = pixels[y * area.width + x]
                for c in 0..<4 { #expect(abs(Int(expected[c]) - Int(actual[c])) <= 1) }
            }
        }
    }

    @Test(arguments: TIFFCompression.allCases)
    func sliceTIFFUsesTheRequestedCompression(compression: TIFFCompression) throws {
        var document = Self.fixture()
        let area = IntRect(x: 4, y: 2, width: 10, height: 61)
        document.slices = [Slice(rect: area, name: "Crop")]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var options = ExportOptions()
        options.tiffCompression = compression
        let files = try SliceExport.write(document, baseName: "Exact", format: .tiff, options: options, to: directory)
        let url = try #require(files.first)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let tiff = try #require(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let expected = [TIFFCompression.none: 1, .lzw: 5, .zip: 8]
        #expect(tiff[kCGImagePropertyTIFFCompression] as? Int == expected[compression])
        let pixels = try Self.decodeTIFF(url, size: area.size)
        for y in 0..<area.height {
            for x in 0..<area.width {
                let expected = Self.encoded(Self.composite(document.layers, at: .init(x: area.x + x, y: area.y + y)))
                let actual = pixels[y * area.width + x]
                for c in 0..<4 { #expect(abs(Int(expected[c]) - Int(actual[c])) <= 1) }
            }
        }
    }

    @Test(arguments: [ExportFormat.png, .jpeg, .heic, .webp, .gif, .bmp])
    func exactFlatExportUsesTheRequestedEncoder(format: ExportFormat) throws {
        let type = try #require(UTType(filenameExtension: format.fileExtension))
        let encoders = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        guard encoders.contains(type.identifier) else { return }
        let size = IntSize(width: 32, height: 24)
        let p = SIMD4<UInt16>(42917, 11293, 30271, 65535)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in p }
        let document = Document(size: size, pixelFormat: .rgba16u, layers: [Layer(name: "Source", content: .pixels(raster))])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + format.fileExtension)
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.scale = 0.5
        options.embedColorProfile = false
        try DocumentActions.exportDocument(document, format: format, options: options, to: url)
        let decoded = try Self.image(url)
        #expect(decoded.width == 16 && decoded.height == 12)
        #expect(decoded.bitsPerComponent == 8)
        let pixels = try #require(PixelBuffer(cgImage: decoded, colorSpace: CGColorSpaceCreateDeviceRGB()))
        let actual = pixels.pixel(8, 6)
        let tolerance = format.supportsQuality ? 8.0 / 255 : 1.0 / 255
        for c in 0..<3 { #expect(abs(Double(actual[c]) - Double(p[c]) / 65535) <= tolerance) }
    }

    @Test(.enabled(if: (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.avif") == true,
                   "ImageIO has no AVIF encoder."))
    func avifSliceUsesTheCropScaleAndProfile() async throws {
        let size = IntSize(width: 37, height: 31)
        let docProfile = WorkingColorProfile.displayP3
        var document = Document(size: size, workingProfile: docProfile, background: RGBA(r: 0.7, g: 0.25, b: 0.1))
        document.slices = [Slice(rect: IntRect(x: 3, y: 4, width: 17, height: 13), name: "crop")]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = ExportOptions()
        options.scale = 0.5
        options.sixteenBit = true
        let snapshot = document
        let exportOptions = options
        let files = try await DocumentActions.runExport(format: .avif) {
            try SliceExport.write(snapshot, baseName: "Image", format: .avif, options: exportOptions, to: folder)
        }.get()
        #expect(files.map(\.lastPathComponent) == ["Image-crop.avif"])
        let doc = try DocumentIO.read(from: #require(files.first))
        #expect(doc.size == IntSize(width: 9, height: 7))
        #expect(doc.bitDepth == .sixteen)
        #expect(doc.colorProfile.bytes == docProfile.bytes)
    }

    static func image(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// Uses ImageIO as an independent TIFF decoder. Read the provider without drawing or color matching.
    static func decodeTIFF(_ url: URL, size: IntSize) throws -> [SIMD4<UInt16>] {
        let image = try image(url)
        try #require(image.width == size.width && image.height == size.height)
        try #require(image.bitsPerComponent == 16 && image.bitsPerPixel == 64 && image.alphaInfo == .last)
        let data = try #require(image.dataProvider?.data)
        let raw = try #require(CFDataGetBytePtr(data))
        let bigEndian = image.bitmapInfo.contains(.byteOrder16Big)
        var pixels: [SIMD4<UInt16>] = []
        for y in 0..<size.height {
            for x in 0..<size.width {
                let offset = y * image.bytesPerRow + x * 8
                var value = SIMD4<UInt16>.zero
                for c in 0..<4 {
                    let a = UInt16(raw[offset + c * 2]), b = UInt16(raw[offset + c * 2 + 1])
                    value[c] = bigEndian ? (a << 8) | b : (b << 8) | a
                }
                pixels.append(value)
            }
        }
        return pixels
    }

    private static func referenceTaps(_ index: Int, source: Int, output: Int) -> [(Int, Double)] {
        if source == output { return [(index, 1)] }
        let ratio = Double(source) / Double(output)
        if ratio > 1 {
            let lo = Double(index) * ratio, hi = Double(index + 1) * ratio
            return (0..<source).compactMap { sample in
                let weight = min(hi, Double(sample + 1)) - max(lo, Double(sample))
                return weight > 0 ? (sample, weight / ratio) : nil
            }
        }
        let center = (Double(index) + 0.5) * ratio - 0.5
        let left = Int(floor(center)) - 1
        return (left..<left + 4).map { sample in
            let d = abs(center - Double(sample))
            let weight = d < 1 ? 1.5 * pow(d, 3) - 2.5 * pow(d, 2) + 1 : -0.5 * pow(d, 3) + 2.5 * pow(d, 2) - 4 * d + 2
            return (min(max(0, sample), source - 1), weight)
        }
    }

    static func fixture() -> Document {
        let size = IntSize(width: 19, height: 73)
        let area = IntRect(size: size)
        var lower = RasterContent(format: .rgba16u)
        lower.editExact16(in: area) { p, _ in
            SIMD4(UInt16(64871 - p.x * 425), UInt16(151 + p.y * 811), UInt16(36901 + p.x * 913),
                  p.y < 6 ? (p.x < 3 ? 0 : 3) : UInt16(20593 + p.x * 1779))
        }
        var upper = RasterContent(format: .rgba16u)
        upper.editExact16(in: area) { p, _ in
            SIMD4(UInt16(731 + p.x * 1831), UInt16(41129 + p.y * 273), UInt16(58471 - p.x * 931),
                  p.y < 6 ? 0 : UInt16(61093 - p.y * 723))
        }
        var top = Layer(name: "Above", content: .pixels(upper))
        top.opacity = 0.69137
        var mask = LayerMask(size: .zero)
        mask.setWordBuffer(GrayMask16(size: size, data: (0..<area.area).map { UInt16(28511 + ($0 * 1123) % 34000) }))
        top.mask = mask
        return Document(size: size, pixelFormat: .rgba16f, layers: [Layer(name: "Below", content: .pixels(lower)), top])
    }

    static func composite(_ layers: [Layer], at point: IntPoint) -> SIMD4<Double> {
        var result = SIMD4<Double>.zero
        for layer in layers {
            let words = layer.raster?.exact16Pixel(at: point) ?? .zero
            let coverage = Double(layer.mask?.code(atDocument: point) ?? 65535) / 65535
            let source = Exact16ResamplingReference.associated(words) * (Double(layer.opacity) * coverage)
            result = source + result * (1 - source.w)
        }
        return result
    }

    static func encoded(_ value: SIMD4<Double>) -> SIMD4<UInt16> {
        guard value.w > 0 else { return .zero }
        let code = Exact16ResamplingReference.code
        return SIMD4(code(value.x / value.w), code(value.y / value.w), code(value.z / value.w), code(value.w))
    }

    /// Decodes the PNG container and scanline filters directly, avoiding ImageIO's alpha conversion.
    static func decodePNG(_ url: URL, size: IntSize) throws -> [SIMD4<UInt16>] {
        let png = try Data(contentsOf: url)
        func big32(_ offset: Int) -> UInt32 {
            png[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        try #require(png.count > 33 && png.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]))
        try #require(big32(16) == size.width && big32(20) == size.height)
        try #require(png[24] == 16 && png[25] == 6 && png[28] == 0)
        var body = Data()
        var offset = 8
        while offset + 12 <= png.count {
            let count = Int(big32(offset))
            try #require(offset + 12 + count <= png.count)
            if png[(offset + 4)..<(offset + 8)] == Data("IDAT".utf8) {
                body.append(png[(offset + 8)..<(offset + 8 + count)])
            }
            offset += 12 + count
        }
        let rowBytes = size.width * 8
        var length = uLong((rowBytes + 1) * size.height)
        let expectedLength = length
        var inflated = [UInt8](repeating: 0, count: Int(length))
        let result = inflated.withUnsafeMutableBufferPointer { out in
            body.withUnsafeBytes { bytes in
                uncompress(out.baseAddress, &length, bytes.bindMemory(to: UInt8.self).baseAddress, uLong(bytes.count))
            }
        }
        try #require(result == Z_OK && length == expectedLength)
        var previous = [UInt8](repeating: 0, count: rowBytes)
        var output: [SIMD4<UInt16>] = []
        for y in 0..<size.height {
            let start = y * (rowBytes + 1)
            let filter = inflated[start]
            try #require(filter <= 4)
            var row = [UInt8](repeating: 0, count: rowBytes)
            for i in 0..<rowBytes {
                let a = i >= 8 ? Int(row[i - 8]) : 0
                let b = Int(previous[i])
                let c = i >= 8 ? Int(previous[i - 8]) : 0
                let pa = abs(b - c), pb = abs(a - c), pc = abs(a + b - 2 * c)
                let predictor: Int = switch filter {
                case 1: a
                case 2: b
                case 3: (a + b) / 2
                case 4: pa <= pb && pa <= pc ? a : pb <= pc ? b : c
                default: 0
                }
                row[i] = inflated[start + i + 1] &+ UInt8(predictor)
            }
            for i in stride(from: 0, to: rowBytes, by: 8) {
                func word(_ index: Int) -> UInt16 { (UInt16(row[i + index]) << 8) | UInt16(row[i + index + 1]) }
                output.append(SIMD4(word(0), word(2), word(4), word(6)))
            }
            previous = row
        }
        return output
    }
}
