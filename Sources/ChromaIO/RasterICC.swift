import ChromaCore
import Foundation
import zlib

/// ICC payload locations in image containers. CoreGraphics handles are used for rendering only.
enum RasterICC {
    static let maximumSize = 64 * 1024 * 1024

    enum Container {
        case png, jpeg, tiff, heif, webp, bitmap, jpeg2000, gif, other

        init(_ type: String) {
            switch type {
            case "public.png": self = .png
            case "public.jpeg": self = .jpeg
            case "public.tiff": self = .tiff
            case "public.heic", "public.heics", "public.heif", "public.avif": self = .heif
            case "org.webmproject.webp": self = .webp
            case "com.microsoft.bmp": self = .bitmap
            case "public.jpeg-2000": self = .jpeg2000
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
            return try webPProfile(in: data).map { try payload(data, $0.payload) }
        case .bitmap:
            return try bitmapProfile(in: data).map { try payload(data, $0) }
        case .jpeg2000:
            guard let header = try ICCBoxes.children(data, in: 0..<data.count).first(where: { $0.type == "jp2h" }) else { return nil }
            for box in try ICCBoxes.children(data, in: header.body) where box.type == "colr" && box.body.count > 3 {
                if [2, 3].contains(data[box.body.lowerBound]) {
                    return try payload(data, box.body.lowerBound + 3..<box.body.upperBound)
                }
            }
            return nil
        case .gif: return try gifProfile(in: data)?.bytes
        case .other: return nil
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

    static func jpegProfile(in data: Data) throws -> (bytes: Data?, segments: [Range<Int>], components: Int?) {
        var segments: [Range<Int>] = []
        var parts: [Int: Range<Int>] = [:]
        var total: Int?
        var components: Int?
        var start = 2
        while start <= data.count - 2, data[start] == 255 {
            let markerStart = start
            repeat { start += 1 } while start < data.count && data[start] == 255
            guard start < data.count else { break }
            let marker = data[start]
            start += 1
            if marker == 0xda || marker == 0xd9 { break }
            if marker == 0x01 || (0xd0...0xd7).contains(marker) { continue }
            guard start <= data.count - 2 else { throw IOError.corrupt("incomplete JPEG segment") }
            let length = number(data, start, 2)
            guard length >= 2, length <= data.count - start else { throw IOError.corrupt("invalid JPEG segment") }
            let end = start + length
            if (0xc0...0xcf).contains(marker), ![0xc4, 0xc8, 0xcc].contains(marker), length >= 8 {
                components = Int(data[start + 7])
            }
            if marker == 0xe2, length >= 14, tag(data, start + 2, "ICC_PROFILE\0") {
                guard length >= 16 else { throw IOError.corrupt("incomplete JPEG ICC segment") }
                let part = Int(data[start + 14]), count = Int(data[start + 15])
                guard part > 0, part <= count, total == nil || total == count, parts[part] == nil else {
                    throw IOError.corrupt("invalid JPEG ICC segment numbering")
                }
                total = count
                parts[part] = (start + 16)..<end
                segments.append(markerStart..<end)
            }
            start = end
        }
        guard let total else { return (nil, [], components) }
        var bytes = Data()
        for part in 1...total {
            guard let range = parts[part] else { throw IOError.corrupt("missing JPEG ICC segment") }
            bytes.append(contentsOf: data[range])
        }
        return (bytes, segments, components)
    }

    static func webPProfile(in data: Data) throws -> (chunk: Range<Int>, payload: Range<Int>)? {
        var start = 12
        while start <= data.count - 8 {
            let count = number(data, start + 4, 4, little: true)
            let padded = count + count % 2
            guard padded <= data.count - start - 8 else { throw IOError.corrupt("invalid WebP chunk") }
            if tag(data, start, "ICCP") { return (start..<start + 8 + padded, start + 8..<start + 8 + count) }
            start += 8 + padded
        }
        return nil
    }

    static func bitmapProfile(in data: Data) throws -> Range<Int>? {
        guard data.count >= 14 + 124, number(data, 14, 4, little: true) >= 124 else { return nil }
        let kind = number(data, 14 + 56, 4, little: true)
        if kind == 0x4c494e4b { throw IOError.unsupportedFormat("a BMP with an external linked profile") }
        guard kind == 0x4d424544 else { return nil }
        let start = 14 + number(data, 14 + 112, 4, little: true)
        return start..<start + number(data, 14 + 116, 4, little: true)
    }

    static func gifProfile(in data: Data) throws -> (bytes: Data, extensionRange: Range<Int>)? {
        guard data.count >= 13 else { return nil }
        func tableSize(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        var cursor = 13 + tableSize(data[10])
        while cursor < data.count {
            let beginning = cursor
            let marker = data[cursor]
            cursor += 1
            var isICC = false
            switch marker {
            case 0x3b: return nil
            case 0x21:
                guard cursor < data.count else { throw IOError.corrupt("invalid GIF extension") }
                isICC = data[cursor] == 0xff && cursor + 13 <= data.count
                    && data[cursor + 1] == 11 && tag(data, cursor + 2, "ICCRGBG1012")
                cursor += isICC ? 13 : 1
            case 0x2c:
                guard cursor + 9 < data.count else { throw IOError.corrupt("invalid GIF image descriptor") }
                cursor += 10 + tableSize(data[cursor + 8])
            default: throw IOError.corrupt("invalid GIF block")
            }
            var profile = Data()
            while cursor < data.count {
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
            if isICC { return (profile, beginning..<cursor) }
        }
        return nil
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
