import Foundation

extension RasterICCExport {
    static func webPEdits(_ profile: Data?, in data: Data) throws -> [Edit] {
        let info = try RasterICC.webPChunks(in: data)
        guard RasterICC.number(data, 4, 4, little: true) == data.count - 8 else {
            throw IOError.corrupt("unexpected data outside the WebP RIFF container")
        }
        guard profile != nil || info.profile != nil else { return [] }
        var chunk = Data()
        if let profile {
            chunk.append(contentsOf: "ICCP".utf8)
            chunk.append(try littleWord(profile.count))
            chunk.append(profile)
            if !profile.count.isMultiple(of: 2) { chunk.append(0) }
        }

        var changes: [Edit]
        if let extended = info.extended {
            let offset = extended.lowerBound + 8
            let flags = profile == nil ? data[offset] & ~0x20 : data[offset] | 0x20
            changes = [Edit(range: offset..<offset + 1, bytes: Data([flags]))]
            let insertion = extended.upperBound..<extended.upperBound
            changes.append(Edit(range: info.profile?.chunk ?? insertion, bytes: chunk))
        } else {
            guard let image = info.image else { throw IOError.writeFailed("missing WebP image chunk") }
            let start = image.lowerBound + 8
            let width: Int, height: Int, alpha: UInt8
            if RasterICC.tag(data, image.lowerBound, "VP8L") {
                guard image.count >= 13, data[start] == 0x2f else { throw IOError.corrupt("invalid lossless WebP header") }
                let bits = RasterICC.number(data, start + 1, 4, little: true)
                width = (bits & 0x3fff) + 1
                height = ((bits >> 14) & 0x3fff) + 1
                alpha = bits & (1 << 28) == 0 ? 0 : 0x10
            } else {
                guard image.count >= 18, data[start] & 1 == 0,
                      data[start + 3..<start + 6].elementsEqual([0x9d, 0x01, 0x2a]) else {
                    throw IOError.corrupt("invalid lossy WebP header")
                }
                width = RasterICC.number(data, start + 6, 2, little: true) & 0x3fff
                height = RasterICC.number(data, start + 8, 2, little: true) & 0x3fff
                alpha = 0
            }
            guard width > 0, height > 0 else { throw IOError.corrupt("invalid WebP dimensions") }
            var header = Data("VP8X".utf8)
            header.append(try littleWord(10))
            header.append(contentsOf: [0x20 | alpha, 0, 0, 0])
            header.append(contentsOf: try littleWord(width - 1).prefix(3))
            header.append(contentsOf: try littleWord(height - 1).prefix(3))
            header.append(chunk)
            changes = [Edit(range: 12..<12, bytes: header)]
        }
        let delta = changes.reduce(0) { $0 + $1.bytes.count - $1.range.count }
        changes.insert(Edit(range: 4..<8, bytes: try littleWord(data.count + delta - 8)), at: 0)
        return changes
    }

    static func bitmapEdits(_ profile: Data?, in data: Data) throws -> [Edit] {
        let existing = try RasterICC.bitmapProfile(in: data)
        guard profile != nil || existing != nil else { return [] }
        let headerSize = RasterICC.number(data, 14, 4, little: true)
        let pixels = RasterICC.number(data, 10, 4, little: true)
        guard [40, 52, 56, 108, 124].contains(headerSize),
              pixels >= 14 + headerSize, pixels < data.count else {
            throw IOError.writeFailed("unsupported BMP encoder header")
        }
        // A 40-byte BITFIELDS header stores its masks directly before the palette.
        let compression = RasterICC.number(data, 30, 4, little: true)
        let masks = headerSize == 40 && (compression == 3 || compression == 6) ? (compression == 3 ? 12 : 16) : 0
        let headerEnd = 14 + headerSize + masks
        guard headerEnd <= pixels else { throw IOError.corrupt("incomplete BMP bit masks") }

        var header = Data(count: 124)
        header.replaceSubrange(0..<headerEnd - 14, with: data[14..<headerEnd])
        header.replaceSubrange(0..<4, with: try littleWord(124))
        header.replaceSubrange(56..<60, with: try littleWord(profile == nil ? 0x73524742 : 0x4d424544))
        header.replaceSubrange(108..<124, with: Data(count: 16))
        header.replaceSubrange(108..<112, with: try littleWord(4)) // Perceptual intent.
        let shift = 124 + 14 - headerEnd
        let removed = existing?.count ?? 0
        let pixelOffset = pixels + shift - ((existing?.upperBound ?? Int.max) <= pixels ? removed : 0)
        let end = data.count + shift - removed
        let padding = profile == nil ? 0 : (4 - (end - 14) % 4) % 4
        var payload = Data(count: padding)
        if let profile {
            header.replaceSubrange(112..<116, with: try littleWord(end + padding - 14))
            header.replaceSubrange(116..<120, with: try littleWord(profile.count))
            payload.append(profile)
        }
        var changes = [Edit(range: 2..<6, bytes: try littleWord(end + payload.count)),
                       Edit(range: 10..<14, bytes: try littleWord(pixelOffset)),
                       Edit(range: 14..<headerEnd, bytes: header)]
        if let existing { changes.append(Edit(range: existing, bytes: Data())) }
        if !payload.isEmpty { changes.append(Edit(range: data.count..<data.count, bytes: payload)) }
        return changes
    }

    static func gifEdits(_ profile: Data?, in data: Data) throws -> [Edit] {
        let existing = try RasterICC.gifProfile(in: data)
        guard let profile else {
            return existing.map { [Edit(range: $0.extensionRange, bytes: Data())] } ?? []
        }
        let start = try RasterICC.gifHeaderEnd(in: data)
        var bytes = Data([0x21, 0xff, 11])
        bytes.append(contentsOf: "ICCRGBG1012".utf8)
        for offset in stride(from: 0, to: profile.count, by: 255) {
            let end = min(offset + 255, profile.count)
            bytes.append(UInt8(end - offset))
            bytes.append(contentsOf: profile[offset..<end])
        }
        bytes.append(0)
        return [Edit(range: 0..<6, bytes: Data("GIF89a".utf8)),
                Edit(range: existing?.extensionRange ?? start..<start, bytes: bytes)]
    }
}
