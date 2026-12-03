@testable import ChromaIO
import ChromaCore
import Foundation
import Testing
import zlib

@Suite struct Exact16FlatTests {
    enum Layout: CaseIterable {
        case gray, rgb, grayAlpha, rgba
        var gray: Bool { self == .gray || self == .grayAlpha }
        var alpha: Bool { self == .grayAlpha || self == .rgba }
        var channels: Int { (gray ? 1 : 3) + (alpha ? 1 : 0) }
        var pngType: UInt8 { switch self { case .gray: 0; case .rgb: 2; case .grayAlpha: 4; case .rgba: 6 } }
    }

    private let size = IntSize(width: 512, height: 128)
    private let alphas: [UInt16] = [0, 1, 2, 65534, 65535]

    @Test(arguments: Layout.allCases, [ExportFormat.png, .tiff])
    func nativeAndFlatRoundTrip(layout: Layout, format: ExportFormat) throws {
        let profile: WorkingColorProfile = layout.gray ? .genericGray() : .adobeRGB
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.\(format.fileExtension)")
        let native = directory.appendingPathComponent("roundtrip.chroma")
        let exported = directory.appendingPathComponent("export.\(format.fileExtension)")
        let pixels = rows(layout)
        let fixture = try format == .png ? png(pixels, layout: layout, profile: profile.bytes)
            : tiff(pixels, layout: layout, profile: profile.bytes)
        try fixture.write(to: original)
        let opened = try DocumentIO.read(from: original)
        #expect(opened.pixelFormat == .rgba16u)
        #expect(opened.colorMode == (layout.gray ? .grayscale : .rgb))
        #expect(opened.colorProfile.bytes == profile.bytes)
        try check(opened, layout: layout)
        try DocumentIO.writeNative(opened, to: native)
        let reopened = try DocumentIO.read(from: native)
        #expect(reopened.colorProfile.bytes == profile.bytes)
        try check(reopened, layout: layout)

        var options = ExportOptions()
        options.sixteenBit = true
        options.tiffCompression = .none
        let unusedComposite = PixelBuffer(size: .init(width: 1, height: 1))
        try DocumentIO.export(document: reopened, flattened: unusedComposite, format: format, options: options, to: exported)
        let file = try Data(contentsOf: exported)
        let (samples, icc) = try format == .png
            ? independentlyDecodePNG(file, layout: layout, profileSize: profile.bytes.count)
            : independentlyDecodeTIFF(file, layout: layout)
        #expect(icc == profile.bytes)
        #expect(samples == rows(layout))
    }

    @Test(arguments: [ExportFormat.png, .tiff])
    func opaqueExportOmitsAlpha(format: ExportFormat) throws {
        let size = IntSize(width: 1, height: 1)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in SIMD4(1, 257, 65534, 65535) }
        let layer = Layer(name: "Pixels", content: .pixels(raster))
        let doc = Document(size: size, resolution: 72, workingProfile: .sRGB, pixelFormat: .rgba16u, layers: [layer])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = true
        try DocumentIO.exportExact16(doc, format: format, options: options, to: url)
        let file = try Data(contentsOf: url)
        if format == .png {
            #expect(file[25] == 2)
        } else {
            let directory = try TIFFDirectory(file)
            #expect(!directory.fields.contains { number(file, $0, 2) == 338 })
        }
    }

    @Test(arguments: [Layout.rgba, .grayAlpha])
    func clipboardBandsFormOneLosslessPNGStream(layout: Layout) throws {
        let dimensions = IntSize(width: 1024, height: 1153)
        let profile: WorkingColorProfile = layout.gray ? .genericGray() : .adobeRGB
        func sample(_ x: Int, _ y: Int) -> SIMD4<UInt16> {
            value((x + y * 107) & 0xFFFF, layout: layout)
        }
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: dimensions)) { point, _ in sample(point.x, point.y) }
        let encoded = try DocumentIO.encodeExact16Clipboard(raster, size: dimensions,
                                                            mode: layout.gray ? .grayscale : .rgb, profile: profile)
        let (samples, icc) = try independentlyDecodePNG(encoded, layout: layout, profileSize: profile.bytes.count,
                                                        dimensions: dimensions)
        #expect(icc == profile.bytes)
        var firstMismatch: IntPoint?
        for y in 0..<dimensions.height where firstMismatch == nil {
            for x in [0, 1, 254, 255, 256, 511, 512, 1023] {
                let offset = (y * dimensions.width + x) * layout.channels * 2
                let actual = (0..<layout.channels).map { UInt16(number(samples, offset + $0 * 2, 2)) }
                let expected = sample(x, y)
                let channels = layout.gray ? [expected.x, expected.w] : [expected.x, expected.y, expected.z, expected.w]
                if actual != channels { firstMismatch = IntPoint(x: x, y: y); break }
            }
        }
        #expect(firstMismatch == nil)
    }

    @Test func tiffDeflatePredictorAndAssociatedAlphaFallback() throws {
        let profile = WorkingColorProfile.sRGB
        let pixels = rows(.rgba)
        let compressed = try tiff(pixels, layout: .rgba, profile: profile.bytes, deflate: true)
        let predicted = try #require(try Exact16TIFF.read(compressed))
        #expect(predicted.colorProfile.bytes == profile.bytes)
        try check(predicted, layout: .rgba)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).tiff")
        defer { try? FileManager.default.removeItem(at: url) }
        // Use valid associated color words, independently multiplying the straight fixture by alpha.
        var associatedRows = Data()
        for index in 0..<65536 {
            let sample = value(index, layout: .rgba)
            for channel in 0..<3 {
                let product = UInt64(sample[channel]) * UInt64(sample.w)
                write(UInt16((product + 32767) / 65535), to: &associatedRows)
            }
            write(sample.w, to: &associatedRows)
        }
        let associated = try tiff(associatedRows, layout: .rgba, profile: profile.bytes, alphaTag: 1)
        try associated.write(to: url)
        let opened = try DocumentIO.read(from: url)
        #expect(opened.activeLayer?.raster?.surface.format == .rgba16u)
        #expect(opened.colorProfile.bytes == profile.bytes)

        let clipboard = try DocumentIO.decodeExternalClipboardImage(associated)
        let source = try #require(clipboard.activeLayer?.raster)
        #expect(source.surface.format == .rgba32f)
        let pasted = try source.transferring(from: clipboard.colorProfile, to: profile, format: .rgba16u,
                                                   settings: InkConversionSettings())
        for index in [0, 1, 2, 3, 4, 907, 52209] {
            let point = IntPoint(x: index % size.width, y: index / size.width)
            let original = value(index, layout: .rgba)
            let actual = try #require(pasted.exact16Pixel(at: point))
            #expect(actual.w == original.w)
            for channel in 0..<3 {
                let product = Double(original[channel]) * Double(original.w)
                let associatedCode = (product / 65535).rounded()
                let expected = original.w == 0 ? 0 : Int((associatedCode * 65535 / Double(original.w)).rounded())
                #expect(abs(Int(actual[channel]) - expected) <= 1)
            }
        }
    }

    @Test func directRowsRejectLayoutsThatRequireRecomposition() throws {
        let profile = WorkingColorProfile.sRGB
        let samples = rows(.rgba)
        let associated = try tiff(samples, layout: .rgba, profile: profile.bytes, alphaTag: 1)
        #expect(try Exact16TIFF.read(associated) == nil)
        for tag in [254, 266, 274, 284, 317] {
            let nonDirect = try tiff(samples, layout: .rgba, profile: profile.bytes, override: (tag, 2))
            #expect(try Exact16TIFF.read(nonDirect) == nil, "TIFF tag \(tag)")
        }
        for marker in ["acTL", "eXIf", "sBIT", "tRNS"] {
            let invalid = try png(samples, layout: .rgba, profile: profile.bytes, marker: marker)
            #expect(try Exact16PNG.read(invalid) == nil, "\(marker)")
        }
        let interlaced = try png(samples, layout: .rgba, profile: profile.bytes, interlaced: true)
        #expect(try Exact16PNG.read(interlaced) == nil)
        let raw = try png(samples, layout: .rgba, profile: profile.bytes)
        #expect(throws: IOError.self) { try Exact16PNG.read(raw.dropLast()) }
        let document = try #require(try Exact16PNG.read(raw))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        func export(_ input: Document, format: ExportFormat = .png) throws {
            try DocumentIO.exportExact16(input, format: format, options: options, to: url)
        }
        #expect(throws: IOError.self) { try export(document) }
        options.sixteenBit = true
        options.scale = 0.5
        #expect(throws: IOError.self) { try export(document) }
        options.scale = 1
        #expect(throws: IOError.self) { try export(document, format: .jpeg) }
        var edited = document
        edited.layers[0].opacity = 0.5
        #expect(throws: IOError.self) { try export(edited) }
        edited = document
        edited.layers.append(.pixels("Other"))
        #expect(throws: IOError.self) { try export(edited) }
        edited = document
        edited.layers[0].mask = LayerMask(size: size)
        #expect(throws: IOError.self) { try export(edited) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    private func check(_ document: Document, layout: Layout) throws {
        let raster = try #require(document.activeLayer?.raster)
        #expect(document.size == size)
        var mismatch: Int?
        for index in 0..<65536 {
            let point = IntPoint(x: index % size.width, y: index / size.width)
            let expected = value(index, layout: layout)
            if raster.exact16Pixel(at: point) != expected { mismatch = index; break }
        }
        #expect(mismatch == nil)
    }

    private func value(_ index: Int, layout: Layout, opaque: Bool = false) -> SIMD4<UInt16> {
        let r = UInt16(index)
        let g = layout.gray ? r : ~r
        let b = layout.gray ? r : r &* 271
        return SIMD4(r, g, b, layout.alpha && !opaque ? alphas[index % alphas.count] : .max)
    }

    private func rows(_ layout: Layout, opaque: Bool = false) -> Data {
        var rows = Data()
        for index in 0..<65536 {
            let pixel = value(index, layout: layout, opaque: opaque)
            write(pixel.x, to: &rows)
            if !layout.gray { write(pixel.y, to: &rows); write(pixel.z, to: &rows) }
            if layout.alpha { write(pixel.w, to: &rows) }
        }
        return rows
    }

    private func png(_ rows: Data, layout: Layout, profile: Data?, marker: String? = nil,
                     interlaced: Bool = false) throws -> Data {
        var file = Data([137, 80, 78, 71, 13, 10, 26, 10])
        var header = Data()
        write(UInt32(size.width), to: &header)
        write(UInt32(size.height), to: &header)
        header.append(contentsOf: [16, layout.pngType, 0, 0, interlaced ? 1 : 0])
        file.append(chunk("IHDR", header))
        if let profile { file.append(chunk("iCCP", Data("Test\0\0".utf8) + (try compress(profile)))) }
        if let marker { file.append(chunk(marker, Data([0, 0, 0, 0]))) }
        let bytesPerPixel = layout.channels * 2, stride = bytesPerPixel * size.width
        var filtered = Data()
        for y in 0..<size.height {
            let filter = y % 5
            filtered.append(UInt8(filter))
            for x in 0..<stride {
                let i = y * stride + x
                let a = x >= bytesPerPixel ? Int(rows[i - bytesPerPixel]) : 0
                let b = y != 0 ? Int(rows[i - stride]) : 0
                let c = x >= bytesPerPixel && y != 0 ? Int(rows[i - stride - bytesPerPixel]) : 0
                let f: Int
                switch filter {
                case 1: f = a
                case 2: f = b
                case 3: f = (a + b) / 2
                case 4:
                    let p = a + b - c
                    f = [a, b, c].min { abs($0 - p) < abs($1 - p) } ?? 0
                default: f = 0
                }
                filtered.append(rows[i] &- UInt8(f))
            }
        }
        let encoded = try compress(filtered)
        for start in Swift.stride(from: 0, to: encoded.count, by: 997) {
            file.append(chunk("IDAT", encoded[start..<min(start + 997, encoded.count)]))
        }
        file.append(chunk("IEND", Data()))
        return file
    }

    private func independentlyDecodePNG(_ file: Data, layout: Layout, profileSize: Int,
                                        dimensions: IntSize? = nil) throws -> (Data, Data) {
        #expect(file[24] == 16 && file[25] == layout.pngType)
        var offset = 8
        var compressed = Data()
        var profile = Data()
        while offset + 12 <= file.count {
            let length = number(file, offset, 4)
            let name = String(decoding: file[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let body = file[(offset + 8)..<(offset + 8 + length)]
            switch name {
            case "IDAT": compressed.append(body)
            case "iCCP":
                let terminator = try #require(body.firstIndex(of: 0))
                profile = try expand(body[(terminator + 2)..<body.endIndex], count: profileSize)
            default: break
            }
            offset += length + 12
        }
        let dimensions = dimensions ?? size
        let rowBytes = dimensions.width * layout.channels * 2
        let raw = try expand(compressed, count: (rowBytes + 1) * dimensions.height)
        var rows = Data()
        for start in stride(from: 0, to: raw.count, by: rowBytes + 1) {
            #expect(raw[start] == 0)
            rows.append(raw[(start + 1)..<(start + 1 + rowBytes)])
        }
        return (rows, profile)
    }

    private func tiff(_ pixels: Data, layout: Layout, profile: Data, alphaTag: Int = 2,
                      override: (Int, Int)? = nil, deflate: Bool = false) throws -> Data {
        // Little-endian fixture with one chunky strip and external arrays for RGB bits/ICC.
        var strip = Data()
        let rowSize = size.width * layout.channels * 2
        for index in stride(from: 0, to: pixels.count, by: 2) {
            let current = UInt16(number(pixels, index, 2))
            let left = index % rowSize >= layout.channels * 2
                ? UInt16(number(pixels, index - layout.channels * 2, 2)) : 0
            write(deflate ? current &- left : current, to: &strip, little: true)
        }
        if deflate { strip = try compress(strip) }
        var fields = [256: (4, size.width), 257: (4, size.height), 259: (3, deflate ? 8 : 1), 262: (3, layout.gray ? 1 : 2),
                      273: (4, 8), 277: (3, layout.channels), 278: (4, size.height), 279: (4, strip.count)]
        if deflate { fields[317] = (3, 2) }
        if layout.alpha { fields[338] = (3, alphaTag) }
        if let (tag, code) = override { fields[tag] = (3, code) }
        let padding = strip.count.isMultiple(of: 2) ? 0 : 1
        let ifd = 8 + strip.count + padding
        let extra = ifd + 2 + (fields.count + 2) * 12 + 4
        var out = Data([0x49, 0x49, 42, 0])
        write(UInt32(ifd), to: &out, little: true)
        out.append(strip)
        if padding != 0 { out.append(0) }
        write(UInt16(fields.count + 2), to: &out, little: true)
        for tag in (Array(fields.keys) + [258, 34675]).sorted() {
            write(UInt16(tag), to: &out, little: true)
            if tag == 258 {
                write(UInt16(3), to: &out, little: true)
                write(UInt32(layout.channels), to: &out, little: true)
                write(UInt32(layout.gray ? (layout.alpha ? 0x00100010 : 16) : extra), to: &out, little: true)
            } else if tag == 34675 {
                write(UInt16(7), to: &out, little: true)
                write(UInt32(profile.count), to: &out, little: true)
                write(UInt32(extra + (layout.gray ? 0 : layout.channels * 2)), to: &out, little: true)
            } else if let field = fields[tag] {
                write(UInt16(field.0), to: &out, little: true)
                write(UInt32(1), to: &out, little: true)
                write(UInt32(field.1), to: &out, little: true)
            }
        }
        write(UInt32(0), to: &out, little: true)
        if !layout.gray {
            for _ in 0..<layout.channels { write(UInt16(16), to: &out, little: true) }
        }
        out.append(profile)
        return out
    }

    private func independentlyDecodeTIFF(_ file: Data, layout: Layout) throws -> (Data, Data) {
        #expect(file.prefix(4) == Data([0x4d, 0x4d, 0, 42]))
        let directory = number(file, 4, 4)
        var strips: [Int] = [], lengths: [Int] = []
        var profile = Data()
        for i in 0..<number(file, directory, 2) {
            let field = directory + 2 + i * 12
            let count = number(file, field + 4, 4)
            let offset = number(file, field + 8, 4)
            switch number(file, field, 2) {
            case 258:
                #expect(count == layout.channels)
                #expect(number(file, count <= 2 ? field + 8 : offset, 2) == 16)
            case 273, 279:
                let values = (0..<count).map { number(file, (count == 1 ? field + 8 : offset) + 4 * $0, 4) }
                if number(file, field, 2) == 273 { strips = values } else { lengths = values }
            case 338: #expect(number(file, field + 8, 2) == 2)
            case 34675: profile = file.subdata(in: offset..<(offset + count))
            default: break
            }
        }
        var rows = Data()
        for (strip, length) in zip(strips, lengths) { rows.append(file[strip..<(strip + length)]) }
        return (rows, profile)
    }

    private func write<T: FixedWidthInteger>(_ value: T, to data: inout Data, little: Bool = false) {
        withUnsafeBytes(of: little ? value.littleEndian : value.bigEndian) { data.append(contentsOf: $0) }
    }

    private func number(_ data: Data, _ offset: Int, _ size: Int) -> Int {
        data[offset..<(offset + size)].reduce(0) { $0 * 256 + Int($1) }
    }

    private func compress(_ data: Data) throws -> Data {
        var out = Data(count: Int(compressBound(uLong(data.count))))
        var count = uLong(out.count)
        let status = out.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compress2(target.bindMemory(to: Bytef.self).baseAddress, &count,
                          source.bindMemory(to: Bytef.self).baseAddress, uLong(source.count), Z_BEST_SPEED)
            }
        }
        try #require(status == Z_OK)
        return out.prefix(Int(count))
    }

    private func expand(_ data: Data, count: Int) throws -> Data {
        var out = Data(count: count)
        var length = uLong(count)
        let status = out.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                uncompress(target.bindMemory(to: Bytef.self).baseAddress, &length,
                           source.bindMemory(to: Bytef.self).baseAddress, uLong(source.count))
            }
        }
        try #require(status == Z_OK && length == count)
        return out
    }

    private func chunk(_ type: String, _ data: Data) -> Data {
        let nameAndData = Data(type.utf8) + data
        var result = Data()
        write(UInt32(data.count), to: &result)
        result.append(nameAndData)
        let crc = nameAndData.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, UInt32(raw.count))
        }
        write(UInt32(crc), to: &result)
        return result
    }
}
