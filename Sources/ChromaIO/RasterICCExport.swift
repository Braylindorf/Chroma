import Foundation
import zlib

/// Restores the embedded payload after ImageIO encodes and potentially normalizes the profile.
enum RasterICCExport {
    private struct Edit {
        let range: Range<Int>
        let bytes: Data
    }

    static func exact(_ profile: Data?, in data: Data, container: RasterICC.Container) throws -> Data {
        let changes = try edits(profile, in: data, container: container)
        guard !changes.isEmpty else { return data }
        var result = data
        for edit in changes.reversed() { result.replaceSubrange(edit.range, with: edit.bytes) }
        return result
    }

    static func restore(_ profile: Data?, in url: URL, container: RasterICC.Container) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let changes = try edits(profile, in: data, container: container)
        guard !changes.isEmpty else { return }

        // Fixed-size changes and appends can be written where they are. PNG and JPEG may need
        // to shift the compressed pixel payload. Keep that copy bounded and inside the save transaction.
        if changes.allSatisfy({ $0.range.count == $0.bytes.count || $0.range == data.count..<data.count }) {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            for edit in changes {
                try file.seek(toOffset: UInt64(edit.range.lowerBound))
                try file.write(contentsOf: edit.bytes)
            }
        } else {
            try FileIO.atomically(to: url) { file in
                var position = 0
                func copy(until end: Int) throws {
                    while position < end {
                        let limit = min(end, position + 1024 * 1024)
                        try file.write(contentsOf: data[position..<limit])
                        position = limit
                    }
                }
                for edit in changes {
                    try copy(until: edit.range.lowerBound)
                    try file.write(contentsOf: edit.bytes)
                    position = edit.range.upperBound
                }
                try copy(until: data.count)
            }
        }
    }

    private static func edits(_ profile: Data?, in data: Data, container: RasterICC.Container) throws -> [Edit] {
        if container == .png { return try pngEdits(profile, in: data) }
        guard let profile else { return [] }
        switch container {
        case .jpeg, .tiff, .heif, .webp, .bitmap, .gif: break
        default: return []
        }

        let previous = try RasterICC.read(data, container: container)
        if previous == profile { return [] }
        switch container {
        case .jpeg:
            let original = try RasterICC.jpegProfile(in: data).segments
            let maximum = 65519
            let count = (profile.count + maximum - 1) / maximum
            guard let total = UInt8(exactly: count) else { throw IOError.writeFailed("JPEG ICC profile is too large") }
            var bytes = Data()
            for i in 0..<count {
                let start = i * maximum
                let end = min(profile.count, start + maximum)
                bytes.append(contentsOf: [255, 226])
                bytes.appendBE(UInt16(end - start + 16))
                bytes.append(contentsOf: "ICC_PROFILE\0".utf8)
                bytes.append(contentsOf: [UInt8(i + 1), total])
                bytes.append(contentsOf: profile[start..<end])
            }
            if original.isEmpty { return [Edit(range: 2..<2, bytes: bytes)] }
            return original.enumerated().map { Edit(range: $0.element, bytes: $0.offset == 0 ? bytes : Data()) }
        case .tiff:
            guard let entry = try TIFFRGBProfile.entry(in: data) else {
                throw IOError.writeFailed("ImageIO omitted the TIFF ICC field")
            }
            if entry.payload.count == profile.count { return [Edit(range: entry.payload, bytes: profile)] }
            let alignment = entry.width == 8 ? 8 : 2
            let padding = (alignment - data.count % alignment) % alignment
            var offset = UInt64(data.count + padding)
            var count = UInt64(profile.count)
            guard entry.width == 8 || offset <= UInt32.max else {
                throw IOError.writeFailed("RGB ICC data exceeds classic TIFF limits")
            }
            func field(_ value: inout UInt64) -> Data {
                value = value.littleEndian
                let bytes = withUnsafeBytes(of: value) { Data($0.prefix(entry.width)) }
                return entry.little ? bytes : Data(bytes.reversed())
            }
            var fields = field(&count)
            fields.append(field(&offset))
            var payload = Data(count: padding)
            payload.append(profile)
            return [Edit(range: entry.field + 4..<entry.field + 4 + 2 * entry.width, bytes: fields),
                    Edit(range: data.count..<data.count, bytes: payload)]
        case .heif:
            return try heifEdits(profile, in: data)
        case .webp:
            guard let entry = try RasterICC.webPProfile(in: data) else { return [] }
            let padded = profile.count + profile.count % 2
            var chunk = Data("ICCP".utf8)
            chunk.append(try littleWord(profile.count))
            chunk.append(profile)
            if padded != profile.count { chunk.append(0) }
            let riffSize = try littleWord(data.count - entry.chunk.count + chunk.count - 8)
            return [Edit(range: 4..<8, bytes: riffSize), Edit(range: entry.chunk, bytes: chunk)]
        case .bitmap:
            guard let range = try RasterICC.bitmapProfile(in: data) else { return [] }
            if range.count == profile.count { return [Edit(range: range, bytes: profile)] }
            let offset = try littleWord(data.count - 14)
            let size = try littleWord(profile.count)
            return [Edit(range: 2..<6, bytes: try littleWord(data.count + profile.count)),
                    Edit(range: 126..<134, bytes: offset + size),
                    Edit(range: data.count..<data.count, bytes: profile)]
        case .gif:
            guard let entry = try RasterICC.gifProfile(in: data) else { return [] }
            var bytes = Data([0x21, 0xff, 11])
            bytes.append(contentsOf: "ICCRGBG1012".utf8)
            for start in stride(from: 0, to: profile.count, by: 255) {
                let end = min(start + 255, profile.count)
                bytes.append(UInt8(end - start))
                bytes.append(contentsOf: profile[start..<end])
            }
            bytes.append(0)
            return [Edit(range: entry.extensionRange, bytes: bytes)]
        default: return []
        }
    }

    private static func pngEdits(_ profile: Data?, in data: Data) throws -> [Edit] {
        // ImageIO can emit sRGB even for a DeviceRGB image. For tagged output, cICP or sRGB
        // must not conflict with the exact ICC delivered by the exporter.
        let removed: Set<String> = profile == nil ? ["cICP", "iCCP", "sRGB", "gAMA", "cHRM"] : ["cICP", "sRGB"]
        var changes: [Edit] = []
        var start = 33
        while start <= data.count - 12 {
            let name = String(decoding: data[start + 4..<start + 8], as: UTF8.self)
            if name == "IDAT" || name == "IEND" { break }
            let size = RasterICC.number(data, start, 4) + 12
            guard size <= data.count - start else { throw IOError.writeFailed("invalid PNG chunk") }
            if removed.contains(name) { changes.append(Edit(range: start..<start + size, bytes: Data())) }
            start += size
        }
        guard let profile, try RasterICC.read(data, container: .png) != profile else { return changes }
        var chunk = Data("iCCPICC Profile\0\0".utf8)
        var compressed = Data(count: Int(compressBound(uLong(profile.count))))
        var count = uLongf(compressed.count)
        let status = compressed.withUnsafeMutableBytes { output in
            profile.withUnsafeBytes { input in
                compress2(output.bindMemory(to: UInt8.self).baseAddress, &count,
                          input.bindMemory(to: UInt8.self).baseAddress, uLong(input.count), Z_DEFAULT_COMPRESSION)
            }
        }
        guard status == Z_OK else { throw IOError.writeFailed("could not compress the PNG ICC profile") }
        compressed.count = Int(count)
        chunk.append(compressed)
        let crc = chunk.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) }
        var bytes = Data()
        bytes.appendBE(UInt32(chunk.count - 4))
        bytes.append(chunk)
        bytes.appendBE(UInt32(crc))
        let replacement = try RasterICC.pngProfile(in: data) ?? 33..<33
        changes.append(Edit(range: replacement, bytes: bytes))
        return changes.sorted { ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound) }
    }

    private static func littleWord(_ value: Int) throws -> Data {
        guard let word = UInt32(exactly: value) else { throw IOError.writeFailed("ICC field exceeds the container size limit") }
        return withUnsafeBytes(of: word.littleEndian) { Data($0) }
    }

    private static func heifEdits(_ profile: Data, in data: Data) throws -> [Edit] {
        guard let entry = try HEIFProfile.profile(in: data, includeCodedColor: true) else {
            throw IOError.writeFailed("ImageIO omitted the HEIC primary color property")
        }
        if let range = entry.payload, range.count == profile.count {
            return [Edit(range: range, bytes: profile)]
        }

        // Move the modified meta box to the end. Existing absolute extents into mdat retain their
        // offsets, and idat extents move together with meta.
        let inner = Data("prof".utf8) + profile
        func box(_ old: ICCBoxes.Box, replacing child: Range<Int>? = nil, with replacement: Data) throws -> Data {
            let body: Data
            if let child {
                body = data.subdata(in: old.body.lowerBound..<child.lowerBound) + replacement
                     + data.subdata(in: child.upperBound..<old.body.upperBound)
            } else {
                body = replacement
            }
            guard let size = UInt32(exactly: body.count + 8) else { throw IOError.writeFailed("HEIC metadata exceeds box limits") }
            var result = Data()
            result.appendBE(size)
            result.append(contentsOf: old.type.utf8)
            result.append(body)
            return result
        }
        let color = try box(entry.color, with: inner)
        let ipco = try box(entry.properties, replacing: entry.color.range, with: color)
        let iprp = try box(entry.itemProperties, replacing: entry.properties.range, with: ipco)
        let meta = try box(entry.metadata, replacing: entry.itemProperties.range, with: iprp)
        var changes = [Edit(range: entry.metadata.range.lowerBound + 4..<entry.metadata.range.lowerBound + 8,
                            bytes: Data("free".utf8))]
        if let final = try ICCBoxes.children(data, in: 0..<data.count).last,
           RasterICC.number(data, final.range.lowerBound, 4) == 0 {
            guard let size = UInt32(exactly: final.range.count) else { throw IOError.writeFailed("HEIC final box exceeds size limits") }
            var bytes = Data()
            bytes.appendBE(size)
            changes.append(Edit(range: final.range.lowerBound..<final.range.lowerBound + 4, bytes: bytes))
        }
        changes.sort { $0.range.lowerBound < $1.range.lowerBound }
        changes.append(Edit(range: data.count..<data.count, bytes: meta))
        return changes
    }
}
