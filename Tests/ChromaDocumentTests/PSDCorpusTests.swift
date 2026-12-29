import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import ImageIO
import Testing
import zlib

@Suite(.serialized)
struct PSDCorpusTests {
    /// `CHROMA_PSD_CORPUS` names the directory from another checkout, such as a worktree.
    private static let root = ProcessInfo.processInfo.environment["CHROMA_PSD_CORPUS"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Local/psd-corpus", isDirectory: true)
    private static let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL } ?? []).filter { ["psd", "psb", "png", "tif", "tiff"].contains($0.pathExtension) }
        .sorted { $0.path < $1.path }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: root.path), "Local PSD corpus is absent"),
          arguments: files)
    func preservesStoredWords(_ url: URL) throws {
        let document = try DocumentIO.read(from: url)
        #expect(document.bitDepth == .sixteen && document.pixelFormat == .rgba16u)
        #expect(document.colorMode == .rgb || document.colorMode == .grayscale)
        for layer in document.allLayers {
            if let raster = layer.raster { #expect(raster.surface.format == .rgba16u) }
            if let mask = layer.mask { #expect(mask.is16Bit) }
        }

        if ["psd", "psb"].contains(url.pathExtension),
           let planes = try PSDPlanes.read(Data(contentsOf: url)) {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(url.pathExtension)")
            defer { try? FileManager.default.removeItem(at: output) }
            let format: ExportFormat = url.pathExtension == "psb" ? .psb : .psd
            try DocumentActions.exportDocument(document, format: format, options: .init(), to: output)
            let data = try Data(contentsOf: output)
            let version = data.dropFirst(4).prefix(2)
            #expect(version == Data([0, format == .psb ? 2 : 1]))
            let written = try #require(try PSDPlanes.read(data))
            #expect(written.count == planes.count)
            for (i, pair) in zip(planes, written).enumerated() {
                #expect(pair.0 == pair.1, "PSD record \(i) changed in \(url.lastPathComponent)")
            }
        } else {
            try compareFlat(document, to: url)
        }
        print("PSD_CORPUS \(url.lastPathComponent)")
    }

    private func compareFlat(_ document: Document, to url: URL) throws {
        // The system decoder presents the saved Alpha 1 selection as image alpha. Compare
        // these flat files against their raw color planes and full opacity independently.
        if url.pathExtension == "psd",
           let colors = try PSDPlanes.flatWithSelection(Data(contentsOf: url), size: document.size) {
            let raster = try #require(document.activeLayer?.raster)
            let width = document.size.width
            let mismatch = (0..<document.size.area).first { i in
                let expected = SIMD4(colors[0][i], colors[colors.count / 2][i], colors[colors.count - 1][i], UInt16.max)
                return raster.exact16Pixel(at: IntPoint(x: i % width, y: i / width)) != expected
            }
            #expect(mismatch == nil)
            return
        }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try #require(image.bitsPerComponent == 16)
        let data = try #require(image.dataProvider?.data as Data?)
        let width = image.width, height = image.height
        try #require(document.size == IntSize(width: width, height: height))
        let raster = try #require(document.activeLayer?.raster)
        let gray = document.colorMode == .grayscale
        let layout = image.alphaInfo
        let first = layout == .first || layout == .noneSkipFirst || layout == .premultipliedFirst
        let associated = layout == .premultipliedFirst || layout == .premultipliedLast
        let opaque = layout == .none || layout == .noneSkipFirst || layout == .noneSkipLast
        let bigEndian = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Big

        let mismatch: IntPoint? = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * image.bytesPerRow + x * image.bitsPerPixel / 8
                    func code(_ index: Int) -> UInt16 {
                        let raw = bytes.loadUnaligned(fromByteOffset: offset + 2 * index, as: UInt16.self)
                        return bigEndian ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
                    }
                    let alpha = opaque ? UInt16.max : code(first ? 0 : (gray ? 1 : 3))
                    func color(_ channel: Int) -> UInt16 {
                        let word = code((first ? 1 : 0) + (gray ? 0 : channel))
                        if !associated { return word }
                        if alpha == 0 { return 0 }
                        return UInt16(clamping: Int((Double(word) * 65535 / Double(alpha)).rounded()))
                    }
                    let point = IntPoint(x: x, y: y)
                    if raster.exact16Pixel(at: point) != SIMD4(color(0), color(1), color(2), alpha) { return point }
                }
            }
            return nil
        }
        #expect(mismatch == nil, "First sample mismatch at \(String(describing: mismatch))")
    }
}

/// Independent 16-bit PSD/PSB decoder for checking the exported editable planes.
private struct PSDPlanes: Equatable {
    var bounds: IntRect
    var maskBounds: IntRect
    var words: [Int: [UInt16]]

    private enum Invalid: Error { case file }

    private struct Cursor {
        var bytes: Data
        var position = 0
        var remaining: Int { bytes.count - position }

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw Invalid.file }
            defer { position += count }
            return bytes.subdata(in: position..<(position + count))
        }

        mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            try take(MemoryLayout<T>.size).withUnsafeBytes { T(bigEndian: $0.loadUnaligned(as: T.self)) }
        }

        mutating func size(_ large: Bool = false) throws -> Int {
            if large {
                guard let length = try Int(exactly: number(UInt64.self)) else { throw Invalid.file }
                return length
            }
            return try Int(number(UInt32.self))
        }

        mutating func rect() throws -> IntRect {
            let top = try Int(number(Int32.self)), left = try Int(number(Int32.self))
            let bottom = try Int(number(Int32.self)), right = try Int(number(Int32.self))
            return IntRect(x: left, y: top, width: right - left, height: bottom - top)
        }

        mutating func plane(_ size: IntSize, large: Bool) throws -> [UInt16] {
            let compression = try number(UInt16.self)
            let count = size.area * 2
            if count == 0 { return [] }
            var raw = Data()
            switch compression {
            case 0: raw = try take(count)
            case 1:
                let lengths = try (0..<size.height).map { _ in try large ? self.size() : Int(number(UInt16.self)) }
                for length in lengths {
                    var row = Cursor(bytes: try take(length))
                    while row.remaining > 0 {
                        let flag = try row.number(Int8.self)
                        if flag >= 0 { raw.append(try row.take(Int(flag) + 1)) }
                        else if flag != .min {
                            raw.append(Data(repeating: try row.number(UInt8.self), count: 1 - Int(flag)))
                        }
                    }
                }
            case 2, 3:
                let packed = try take(remaining)
                raw = Data(count: count)
                var length = uLong(count)
                let status = raw.withUnsafeMutableBytes { dst in
                    packed.withUnsafeBytes { src in
                        uncompress(dst.bindMemory(to: UInt8.self).baseAddress, &length,
                                   src.bindMemory(to: UInt8.self).baseAddress, uLong(src.count))
                    }
                }
                guard status == Z_OK, length == count else { throw Invalid.file }
            default: throw Invalid.file
            }
            guard raw.count == count else { throw Invalid.file }
            var words = raw.withUnsafeBytes { raw in
                (0..<size.area).map { UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) }
            }
            if compression == 3 {
                for row in stride(from: 0, to: words.count, by: size.width) {
                    for x in 1..<size.width { words[row + x] &+= words[row + x - 1] }
                }
            }
            return words
        }
    }

    static func flatWithSelection(_ data: Data, size: IntSize) throws -> [[UInt16]]? {
        var file = Cursor(bytes: data)
        _ = try file.take(12)
        let count = Int(try file.number(UInt16.self))
        _ = try file.take(10)
        let gray = try file.number(UInt16.self) == 1
        guard count == (gray ? 2 : 4) else { return nil }
        _ = try file.take(file.size())
        var resources = Cursor(bytes: try file.take(file.size()))
        var named = false
        while resources.remaining >= 12 {
            _ = try resources.take(4)
            let id = try resources.number(UInt16.self)
            let length = Int(try resources.number(UInt8.self))
            _ = try resources.take(length + (length + 1) % 2)
            let bytes = try resources.take(resources.size())
            if id == 1006 && bytes == Data("\u{7}Alpha 1".utf8) { named = true }
            _ = try resources.take(bytes.count % 2)
        }
        let section = try file.take(file.size())
        guard named, !section.contains(Data("Mt16".utf8)), try file.number(UInt16.self) == 0 else { return nil }
        let colors = try (1..<count).map { _ in
            try file.take(2 * size.area).withUnsafeBytes { bytes in
                (0..<size.area).map { UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 2 * $0, as: UInt16.self)) }
            }
        }
        return colors
    }

    static func read(_ data: Data) throws -> [Self]? {
        var file = Cursor(bytes: data)
        guard try file.take(4) == Data("8BPS".utf8) else { throw Invalid.file }
        let large = try file.number(UInt16.self) == 2
        _ = try file.take(16)
        guard try file.number(UInt16.self) == 16 else { throw Invalid.file }
        let gray = try file.number(UInt16.self) == 1
        _ = try file.take(file.size())
        _ = try file.take(file.size())
        var section = Cursor(bytes: try file.take(file.size(large)))
        if section.remaining == 0 { return nil }
        var layerBytes = try section.take(section.size(large))
        if section.remaining > 0 { _ = try section.take(section.size()) }
        while section.remaining >= 12 {
            let signature = String(decoding: try section.take(4), as: UTF8.self)
            let key = String(decoding: try section.take(4), as: UTF8.self)
            let long = signature == "8B64" || (large && ["LMsk", "FMsk", "Lr16", "Mt16"].contains(key))
            let length = try section.size(long)
            let block = try section.take(length)
            _ = try section.take((4 - length % 4) % 4)
            if key == "Lr16" { layerBytes = block }
        }
        if layerBytes.isEmpty { return nil }
        var layers = Cursor(bytes: layerBytes)
        let count = abs(Int(try layers.number(Int16.self)))
        let records = try (0..<count).map { _ in
            let bounds = try layers.rect()
            let count = try layers.number(UInt16.self)
            let channels = try (0..<count).map { _ in (Int(try layers.number(Int16.self)), try layers.size(large)) }
            _ = try layers.take(12)
            var extra = Cursor(bytes: try layers.take(layers.size()))
            var mask = Cursor(bytes: try extra.take(extra.size()))
            let maskBounds = mask.remaining > 0 ? try mask.rect() : .zero
            return (bounds, channels, maskBounds)
        }
        return try records.map { bounds, channels, maskBounds in
            var words: [Int: [UInt16]] = [:]
            for (id, length) in channels {
                var plane = Cursor(bytes: try layers.take(length))
                let size = id == -2 ? maskBounds.size : bounds.size
                if !size.isEmpty && (-2..<(gray ? 1 : 3)).contains(id) {
                    words[id] = try plane.plane(size, large: large)
                }
            }
            return Self(bounds: bounds.isEmpty ? .zero : bounds, maskBounds: maskBounds, words: words)
        }
    }
}
