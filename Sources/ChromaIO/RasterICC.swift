import ChromaCore
import Foundation
import zlib

/// ICC payload locations in image containers. CoreGraphics handles are used for rendering only.
enum RasterICC {
    static let maximumSize = 64 * 1024 * 1024

    enum Container {
        case png, jpeg, tiff, heif, webp, bitmap, jpeg2000, jpegXL, gif, other

        init(_ type: String) {
            switch type {
            case "public.png": self = .png
            case "public.jpeg": self = .jpeg
            case "public.tiff": self = .tiff
            case "public.heic", "public.heics", "public.heif", "public.avif": self = .heif
            case "org.webmproject.webp": self = .webp
            case "com.microsoft.bmp": self = .bitmap
            case "public.jpeg-2000": self = .jpeg2000
            case "public.jpeg-xl": self = .jpegXL
            case "com.compuserve.gif": self = .gif
            default: self = .other
            }
        }
    }

    static func read(_ data: Data, container: Container) throws -> Data? {
        switch container {
        case .png:
            guard let chunk = try pngProfile(in: data) else { return nil }
            let body = chunk.lowerBound + 8..<chunk.upperBound - 4
            guard let separator = data[body].firstIndex(of: 0), (1...79).contains(separator - body.lowerBound),
                  separator + 2 < body.upperBound, data[separator + 1] == 0,
                  body.upperBound - separator - 2 <= maximumSize + (1 << 16) else {
                throw IOError.corrupt("invalid PNG ICC compression header")
            }
            let compressed = data.subdata(in: (separator + 2)..<body.upperBound)
            var output = Data(count: min(maximumSize, max(4096, compressed.count)))
            while true {
                var count = uLongf(output.count)
                let status = output.withUnsafeMutableBytes { target in
                    compressed.withUnsafeBytes { source in
                        uncompress(target.bindMemory(to: UInt8.self).baseAddress, &count,
                                   source.bindMemory(to: UInt8.self).baseAddress, uLong(source.count))
                    }
                }
                if status == Z_OK { output.count = Int(count); return output }
                guard status == Z_BUF_ERROR, output.count < maximumSize else {
                    throw IOError.corrupt("invalid or oversized PNG ICC profile")
                }
                output = Data(count: min(maximumSize, output.count * 2))
            }
        case .jpeg: return try jpegProfile(in: data).bytes
        case .tiff: return try TIFFRGBProfile.entry(in: data).map { data.subdata(in: $0.payload) }
        case .heif: return try HEIFProfile.profile(in: data)?.payload.map { data.subdata(in: $0) }
        case .webp:
            return try webPChunks(in: data).profile.map { try payload(data, $0.payload) }
        case .bitmap:
            return try bitmapProfile(in: data).map { try payload(data, $0) }
        case .jpeg2000: return try JPEG2000Header(data).profile(in: data)
        case .gif: return try gifProfile(in: data)?.bytes
        case .jpegXL, .other: return nil
        }
    }

    static func pngProfile(in data: Data) throws -> Range<Int>? {
        var start = 8
        var profile: Range<Int>?
        while start <= data.count - 12 {
            if tag(data, start + 4, "IDAT") || tag(data, start + 4, "IEND") { break }
            let count = number(data, start, 4)
            guard count <= data.count - start - 12 else { throw IOError.corrupt("invalid PNG chunk") }
            if tag(data, start + 4, "iCCP") {
                guard profile == nil else { throw IOError.corrupt("duplicate PNG ICC profiles") }
                profile = start..<start + 12 + count
            }
            start += 12 + count
        }
        return profile
    }

    struct JPEGHeader {
        struct Frame {
            let marker: UInt8
            let precision: UInt8
            let width: Int
            let height: Int
            let components: Int
        }

        var frame: Frame?
        /// Whether the frame's length fits its components. Only CMYK files insist on it.
        var invalidFrame = false
        var components: Int? { frame?.components }
        var applicationTransform: UInt8?
        var invalidTransform = false
        var firstScan: Int?
        var bytes: Data?
        var segments: [Range<Int>] = []
    }

    static func jpegProfile(in data: Data) throws -> JPEGHeader {
        var header = JPEGHeader()
        var parts: [Int: Range<Int>] = [:]
        var total: Int?
        var start = 2
        while start <= data.count - 2, data[start] == 255 {
            let markerStart = start
            repeat { start += 1 } while start < data.count && data[start] == 255
            guard start < data.count else { break }
            let marker = data[start]
            start += 1
            if marker == 0xda {
                header.firstScan = markerStart
                break
            }
            if marker == 0xd9 { break }
            if marker == 0x01 || (0xd0...0xd7).contains(marker) { continue }
            guard start <= data.count - 2 else { throw IOError.corrupt("incomplete JPEG segment") }
            let length = number(data, start, 2)
            guard length >= 2, length <= data.count - start else { throw IOError.corrupt("invalid JPEG segment") }
            let end = start + length
            if (0xc0...0xcf).contains(marker), ![0xc4, 0xc8, 0xcc].contains(marker), length >= 8 {
                let components = Int(data[start + 7])
                header.invalidFrame = length != 8 + 3 * components
                header.frame = JPEGHeader.Frame(marker: marker, precision: data[start + 2],
                                                width: number(data, start + 5, 2), height: number(data, start + 3, 2),
                                                components: components)
            }
            if marker == 0xee, length >= 7, tag(data, start + 2, "Adobe") {
                if length < 14 || header.applicationTransform != nil {
                    header.invalidTransform = true
                } else {
                    header.applicationTransform = data[start + 13]
                }
            }
            if marker == 0xe2, length >= 14, tag(data, start + 2, "ICC_PROFILE\0") {
                guard length >= 16 else { throw IOError.corrupt("incomplete JPEG ICC segment") }
                let part = Int(data[start + 14]), count = Int(data[start + 15])
                guard part > 0, part <= count, total == nil || total == count, parts[part] == nil else {
                    throw IOError.corrupt("invalid JPEG ICC segment numbering")
                }
                total = count
                parts[part] = (start + 16)..<end
                header.segments.append(markerStart..<end)
            }
            start = end
        }
        guard let total else { return header }
        var bytes = Data()
        for part in 1...total {
            guard let range = parts[part] else { throw IOError.corrupt("missing JPEG ICC segment") }
            bytes.append(contentsOf: data[range])
        }
        header.bytes = bytes
        return header
    }

    struct WebPChunks {
        var extended: Range<Int>?
        var image: Range<Int>?
        var profile: (chunk: Range<Int>, payload: Range<Int>)?
    }

    static func webPChunks(in data: Data) throws -> WebPChunks {
        guard data.count >= 12, tag(data, 0, "RIFF"), tag(data, 8, "WEBP"),
              number(data, 4, 4, little: true) >= 4,
              number(data, 4, 4, little: true) <= data.count - 8 else {
            throw IOError.corrupt("invalid WebP RIFF header")
        }
        let limit = 8 + number(data, 4, 4, little: true)
        var result = WebPChunks()
        var start = 12
        while start < limit {
            guard start <= limit - 8 else { throw IOError.corrupt("incomplete WebP chunk header") }
            let count = number(data, start + 4, 4, little: true)
            let padded = count + count % 2
            guard padded <= limit - start - 8 else { throw IOError.corrupt("invalid WebP chunk") }
            let end = start + 8 + padded
            if tag(data, start, "VP8X") {
                guard start == 12, count == 10 else { throw IOError.corrupt("invalid WebP extended header") }
                result.extended = start..<end
            } else if tag(data, start, "ICCP") {
                guard result.profile == nil else { throw IOError.corrupt("duplicate WebP ICC profiles") }
                result.profile = (start..<end, start + 8..<start + 8 + count)
            } else if tag(data, start, "VP8 ") || tag(data, start, "VP8L") {
                guard result.image == nil else { throw IOError.corrupt("duplicate WebP image chunks") }
                result.image = start..<start + 8 + count
            }
            start = end
        }
        if result.profile != nil, result.extended == nil {
            throw IOError.corrupt("missing WebP extended header for ICC profile")
        }
        return result
    }

    static func bitmapProfile(in data: Data) throws -> Range<Int>? {
        guard tag(data, 0, "BM"), data.count >= 18 else { throw IOError.corrupt("invalid BMP header") }
        guard number(data, 14, 4, little: true) == 124 else { return nil }
        guard data.count >= 138 else { throw IOError.corrupt("incomplete BMP V5 header") }
        let kind = number(data, 14 + 56, 4, little: true)
        if kind == 0x4c494e4b { throw IOError.unsupportedFormat("a BMP with an external linked profile") }
        guard kind == 0x4d424544 else { return nil }
        let start = 14 + number(data, 14 + 112, 4, little: true)
        let count = number(data, 14 + 116, 4, little: true)
        let pixels = number(data, 10, 4, little: true)
        let pixelBytes = number(data, 34, 4, little: true)
        guard start >= 138, count > 0, count <= maximumSize, count <= data.count - start,
              (start > pixels && start >= pixels + pixelBytes) || start + count <= pixels else {
            throw IOError.corrupt("invalid BMP ICC profile location")
        }
        return start..<start + count
    }

    private static func gifTableSize(_ flags: UInt8) -> Int {
        flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1)
    }

    static func gifHeaderEnd(in data: Data) throws -> Int {
        guard data.count >= 13, tag(data, 0, "GIF87a") || tag(data, 0, "GIF89a") else {
            throw IOError.corrupt("invalid GIF header")
        }
        let end = 13 + gifTableSize(data[10])
        guard end < data.count else { throw IOError.corrupt("incomplete GIF global color table") }
        return end
    }

    static func gifProfile(in data: Data) throws -> (bytes: Data, extensionRange: Range<Int>)? {
        var cursor = try gifHeaderEnd(in: data)
        var found: (bytes: Data, extensionRange: Range<Int>)?
        while cursor < data.count {
            let beginning = cursor
            let marker = data[cursor]
            cursor += 1
            var isICC = false
            switch marker {
            case 0x3b: return found
            case 0x21:
                guard cursor < data.count else { throw IOError.corrupt("invalid GIF extension") }
                isICC = data[cursor] == 0xff && cursor + 13 <= data.count
                    && data[cursor + 1] == 11 && tag(data, cursor + 2, "ICCRGBG1012")
                cursor += isICC ? 13 : 1
            case 0x2c:
                guard cursor + 9 < data.count else { throw IOError.corrupt("invalid GIF image descriptor") }
                cursor += 10 + gifTableSize(data[cursor + 8])
            default: throw IOError.corrupt("invalid GIF block")
            }
            var profile = Data()
            while true {
                guard cursor < data.count else { throw IOError.corrupt("incomplete GIF data block") }
                let count = Int(data[cursor])
                cursor += 1
                if count == 0 { break }
                guard count <= data.count - cursor else { throw IOError.corrupt("invalid GIF block length") }
                if isICC {
                    guard profile.count <= maximumSize - count else { throw IOError.corrupt("oversized GIF ICC profile") }
                    profile.append(contentsOf: data[cursor..<cursor + count])
                }
                cursor += count
            }
            if isICC {
                guard found == nil, !profile.isEmpty else { throw IOError.corrupt("invalid GIF ICC extension") }
                found = (profile, beginning..<cursor)
            }
        }
        throw IOError.corrupt("missing GIF trailer")
    }

    static func payload(_ data: Data, _ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= data.count, range.count <= maximumSize else {
            throw IOError.corrupt("invalid or oversized ICC payload")
        }
        return data.subdata(in: range)
    }

    static func tag(_ data: Data, _ start: Int, _ name: String) -> Bool {
        let count = name.utf8.count
        return start >= 0 && start <= data.count - count && data[start..<start + count].elementsEqual(name.utf8)
    }

    /// Callers bound the field before reading it.
    static func number(_ data: Data, _ start: Int, _ count: Int, little: Bool = false) -> Int {
        var result = 0
        for i in 0..<count {
            result = (result << 8) | Int(data[start + (little ? count - i - 1 : i)])
        }
        return result
    }
}


extension WorkingColorProfile {
    /// Reads the container payload independently of ImageIO's interpretation of the image.
    static func fileGray(_ bytes: Data?, depth: BitDepth, intentionallyUntagged: Bool = false) throws -> Self {
        do {
            let profile = try bytes.map {
                try Self(bytes: $0, origin: .embedded, intentionallyUntagged: intentionallyUntagged)
            } ?? .genericGray(origin: .assumed, intentionallyUntagged: intentionallyUntagged)
            try profile.requireGray(.openPreserving, depth: depth)
            return profile
        } catch {
            throw IOError.corrupt("invalid grayscale ICC profile. \(error.localizedDescription)")
        }
    }

    /// Validates an RGB file characterization and reports errors through the file-reader contract.
    static func fileRGB(_ bytes: Data?, depth: BitDepth, intentionallyUntagged: Bool = false) throws -> Self {
        do {
            let profile = try bytes.map {
                try Self(bytes: $0, origin: .embedded, intentionallyUntagged: intentionallyUntagged)
            } ?? .system(.sRGB, origin: .assumed, intentionallyUntagged: intentionallyUntagged)
            try profile.requireRGB(.openPreserving, depth: depth)
            return profile
        } catch {
            throw IOError.corrupt("invalid RGB ICC profile. \(error.localizedDescription)")
        }
    }
}
