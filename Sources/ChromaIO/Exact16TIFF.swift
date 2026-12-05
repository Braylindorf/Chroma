import ChromaCore
import Foundation

/// The direct TIFF route admits only unsigned, contiguous RGB and BlackIsZero gray strips and tiles.
/// Associated alpha, separate planes, other orientations and other encodings use RasterIO.
enum Exact16TIFF {
    /// Compressed samples that can't be decoded, in a layout this reader supports.
    struct DamagedBlock: Error {
        let reason: any Error
    }

    static func recognizes(_ data: Data) -> Bool {
        data.starts(with: [0x49, 0x49, 42, 0]) || data.starts(with: [0x4d, 0x4d, 0, 42])
            || data.starts(with: [0x49, 0x49, 43, 0]) || data.starts(with: [0x4d, 0x4d, 0, 43])
    }

    static func read(_ data: Data, page: TIFFDirectory? = nil) throws -> Document? {
        guard recognizes(data) else { return nil }
        let directory = try page ?? TIFFDirectory(data)
        let little = directory.little, word = directory.width
        func value(_ offset: Int, _ width: Int) -> Int { RasterICC.number(data, offset, width, little: little) }
        guard page != nil || directory.next(in: data) == 0 else { return nil }
        var fields: [Int: Int] = [:]
        for field in directory.fields {
            guard fields.updateValue(field, forKey: value(field, 2)) == nil else {
                throw IOError.corrupt("duplicate TIFF field")
            }
        }
        func integers(_ tag: Int, limit: Int = 4) throws -> [Int]? {
            guard let field = fields[tag] else { return nil }
            let type = value(field + 2, 2)
            let n = value(field + 4, word)
            let bytes: Int
            switch type {
            case 3: bytes = 2
            case 4: bytes = 4
            case 16 where word == 8: bytes = 8
            default: throw IOError.corrupt("invalid TIFF field type \(tag)")
            }
            guard n > 0, n <= limit else { throw IOError.corrupt("invalid TIFF field \(tag)") }
            let inline = field + 4 + word
            let start = n * bytes <= word ? inline : value(inline, word)
            guard start >= 0, start <= data.count - n * bytes else { throw IOError.corrupt("short TIFF field \(tag)") }
            return (0..<n).map { value(start + $0 * bytes, bytes) }
        }
        func scalar(_ tag: Int, default fallback: Int = 0) throws -> Int {
            try integers(tag, limit: 1)?.first ?? fallback
        }
        guard let bits = try integers(258, limit: 64), bits.allSatisfy({ $0 == 16 }) else { return nil }
        let photo = try scalar(262)
        guard photo == 1 || photo == 2 else { return nil }
        let gray = photo == 1
        let colors = gray ? 1 : 3
        let channels = try scalar(277, default: 1)
        let extra = try integers(338, limit: 64)
        let alpha = channels == colors + 1 && extra == [2]
        guard (channels == colors && extra == nil) || alpha else { return nil }
        guard bits.count == channels,
              try scalar(274, default: 1) == 1, try scalar(284, default: 1) == 1,
              try scalar(266, default: 1) == 1, try scalar(254) == 0, fields[330] == nil,
              ![280, 281, 301, 320, 340, 341].contains(where: { fields[$0] != nil }),
              try (integers(339).map { $0.count == channels && $0.allSatisfy { $0 == 1 } } ?? true)
        else { return nil }
        let compression = try scalar(259, default: 1)
        let predictor = try scalar(317, default: 1)
        guard [1, 5, 8, 32946].contains(compression), predictor == 1 || (predictor == 2 && compression != 1)
        else { return nil }
        let size = try IntSize(width: scalar(256), height: scalar(257))
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else { throw IOError.corrupt("invalid TIFF dimensions") }
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
        let tiled = [322, 323, 324, 325].contains { fields[$0] != nil }
        let blockWidth = tiled ? try scalar(322) : size.width
        let blockHeight = tiled ? try scalar(323) : min(size.height, try scalar(278, default: size.height))
        guard (1...100_000).contains(blockWidth), (1...100_000).contains(blockHeight) else {
            throw IOError.corrupt("invalid TIFF block dimensions")
        }
        let columns = (size.width - 1) / blockWidth + 1
        let blocks = columns * ((size.height - 1) / blockHeight + 1)
        let pixelBytes = channels * 2
        let blockRowBytes = blockWidth * pixelBytes
        let rowBytes = size.width * pixelBytes
        // Cache one tile row, or one decoded strip. Larger scratch layouts use ImageIO.
        if (tiled || compression != 1), columns * blockRowBytes * blockHeight > 64 * 1024 * 1024 { return nil }
        guard let offsets = try integers(tiled ? 324 : 273, limit: blocks),
              let counts = try integers(tiled ? 325 : 279, limit: blocks),
              offsets.count == blocks, counts.count == blocks else { throw IOError.corrupt("missing TIFF blocks") }
        func decodedSize(_ index: Int) -> Int {
            (tiled ? blockHeight : min(blockHeight, size.height - index * blockHeight)) * blockRowBytes
        }
        for i in 0..<blocks {
            guard offsets[i] >= word * 2, offsets[i] <= data.count, counts[i] > 0, counts[i] <= data.count - offsets[i],
                  compression != 1 || counts[i] >= decodedSize(i) else { throw IOError.corrupt("invalid TIFF block size") }
        }
        let profile = try TIFFRGBProfile.entry(in: data, page: directory).map { data.subdata(in: $0.payload) }
        if profile == nil, fields[318] != nil || fields[319] != nil { return nil }

        var resolution = 72.0
        if let field = fields[282], value(field + 2, 2) == 5, value(field + 4, word) == 1 {
            let inline = field + 4 + word
            let location = word == 8 ? inline : value(inline, 4)
            if location <= data.count - 8 {
                let denominator = value(location + 4, 4)
                let unit = try scalar(296, default: 2)
                if denominator > 0, value(location, 4) > 0, unit == 2 || unit == 3 {
                    resolution = Double(value(location, 4)) / Double(denominator) * (unit == 3 ? 2.54 : 1)
                }
            }
        }

        func decode(_ index: Int) throws -> Data {
            let start = offsets[index]
            var block: Data
            do {
                block = try TIFFCompression.decode(data[start..<(start + counts[index])],
                                                   tag: compression, size: decodedSize(index))
            } catch { throw DamagedBlock(reason: error) }
            if predictor == 2 {
                TIFFCompression.horizontal(&block, width: blockWidth, channels: channels, depth: 16,
                                           undo: true, littleEndian: little)
            }
            return block
        }

        var band: [Data] = []
        return try Exact16Rows.document(size: size, gray: gray, alpha: alpha, profile: profile, resolution: resolution,
                                        littleEndian: little) { y in
            let first = y / blockHeight * columns
            let row = y % blockHeight
            if !tiled, compression == 1 {
                let start = offsets[first] + row * rowBytes
                return data[start..<(start + rowBytes)]
            }
            if row == 0 { band = try (first..<(first + columns)).map(decode) }
            let offset = row * blockRowBytes
            if !tiled {
                let start = band[0].startIndex + offset
                return band[0][start..<(start + rowBytes)]
            }
            var result = Data()
            result.reserveCapacity(rowBytes)
            for (column, tile) in band.enumerated() {
                let start = tile.startIndex + offset
                let count = min(blockWidth, size.width - column * blockWidth) * pixelBytes
                result.append(tile[start..<(start + count)])
            }
            return result
        }
    }
}
