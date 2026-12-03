import ChromaCore
import CoreGraphics
import Foundation
import ImageIO

/// ImageIO interleaves separate TIFF color planes but can omit a separate alpha plane.
enum Planar16TIFF {
    struct Alpha: Sendable {
        let words: [UInt16]
        let associated: Bool
    }

    static func alpha(in data: Data, size: IntSize, gray: Bool) throws -> Alpha? {
        guard data.count >= 8 else { return nil }
        let little = data.starts(with: [0x49, 0x49])
        guard little || data.starts(with: [0x4d, 0x4d]) else { return nil }
        func number(_ start: Int, _ width: Int) -> Int {
            RasterICC.number(data, start, width, little: little)
        }
        let big: Bool
        switch number(2, 2) {
        case 42: big = false
        case 43 where data.count >= 16 && number(4, 2) == 8 && number(6, 2) == 0: big = true
        default: return nil
        }
        let word = big ? 8 : 4
        let countWidth = big ? 8 : 2
        let directory = number(big ? 8 : 4, word)
        guard directory >= (big ? 16 : 8), directory <= data.count - countWidth else { return nil }
        let count = number(directory, countWidth)
        let entrySize = 4 + 2 * word
        guard count >= 0, count <= (data.count - directory - countWidth) / entrySize else { return nil }
        var fields: [Int: Int] = [:]
        for i in 0..<count {
            let start = directory + countWidth + i * entrySize
            fields[number(start, 2)] = start
        }

        func integers(_ tag: Int, limit: Int) throws -> [Int]? {
            guard let start = fields[tag] else { return nil }
            let width: Int
            switch number(start + 2, 2) {
            case 3: width = 2
            case 4: width = 4
            case 16 where big: width = 8
            default: throw IOError.corrupt("invalid planar TIFF field \(tag)")
            }
            let count = number(start + 4, word)
            guard count > 0, count <= limit else { throw IOError.corrupt("invalid planar TIFF field count \(tag)") }
            let byteCount = count * width
            let inline = start + 4 + word
            let values = byteCount <= word ? inline : number(inline, word)
            guard values >= 0, values <= data.count - byteCount else { throw IOError.corrupt("truncated planar TIFF field \(tag)") }
            return (0..<count).map { number(values + $0 * width, width) }
        }

        func scalar(_ tag: Int, default fallback: Int = 0) throws -> Int {
            try integers(tag, limit: 1)?.first ?? fallback
        }

        guard try scalar(284, default: 1) == 2 else { return nil }
        let colors = gray ? 1 : 3
        let samples = try scalar(277, default: 1)
        guard samples == colors + 1, try integers(258, limit: samples) == Array(repeating: 16, count: samples),
              let extra = try integers(338, limit: 1)?.first, (0...2).contains(extra),
              try integers(339, limit: samples)?.allSatisfy({ $0 == 1 }) ?? true else { return nil }
        guard try scalar(256) == size.width, try scalar(257) == size.height else { return nil }

        let tiled = fields[324] != nil
        let width = tiled ? try scalar(322) : size.width
        let height = tiled ? try scalar(323) : min(size.height, try scalar(278, default: size.height))
        _ = try FileIO.rasterByteCount(width: width, height: height, stride: 2)
        guard width > 0, height > 0 else { throw IOError.corrupt("invalid planar TIFF block size") }
        let columns = (size.width - 1) / width + 1
        let rows = (size.height - 1) / height + 1
        let blocks = columns * rows
        let entries = blocks * samples
        guard let offsets = try integers(tiled ? 324 : 273, limit: entries), offsets.count == entries,
              let lengths = try integers(tiled ? 325 : 279, limit: entries), lengths.count == entries else {
            throw IOError.corrupt("missing planar TIFF alpha blocks")
        }
        let compression = try scalar(259, default: 1)
        let predictor = try scalar(317, default: 1)
        let fillOrder = try scalar(266, default: 1)
        let words = try [UInt16](unsafeUninitializedCapacity: size.area) { output, initialized in
            for index in 0..<blocks {
                let location = offsets[colors * blocks + index], length = lengths[colors * blocks + index]
                guard location >= 0, length >= 0, location <= data.count - length else {
                    throw IOError.corrupt("invalid planar TIFF alpha block")
                }
                let x = index % columns * width, y = index / columns * height
                let blockHeight = tiled ? height : min(height, size.height - y)
                let image = try strip(data[location..<(location + length)], width: width, height: blockHeight,
                                      little: little, compression: compression, predictor: predictor, fillOrder: fillOrder)
                guard let bytes = image.dataProvider?.data as Data?, image.bitsPerComponent == 16,
                      image.bitsPerPixel == 16, image.bytesPerRow >= width * 2,
                      bytes.count / image.bytesPerRow >= blockHeight else {
                    throw IOError.corrupt("ImageIO did not expose the planar TIFF alpha words")
                }
                let bigEndian = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Big
                bytes.withUnsafeBytes { raw in
                    for row in 0..<min(blockHeight, size.height - y) {
                        let source = row * image.bytesPerRow
                        let destination = (y + row) * size.width + x
                        for column in 0..<min(width, size.width - x) {
                            let word = raw.loadUnaligned(fromByteOffset: source + column * 2, as: UInt16.self)
                            output[destination + column] = bigEndian ? UInt16(bigEndian: word) : UInt16(littleEndian: word)
                        }
                    }
                }
            }
            initialized = size.area
        }
        return Alpha(words: words, associated: extra == 1)
    }

    /// A plane block uses the same compression as a single-channel strip. Give ImageIO a small
    /// grayscale directory pointing at that encoded block, with one sample and no color profile.
    private static func strip(_ encoded: Data, width: Int, height: Int, little: Bool,
                              compression: Int, predictor: Int, fillOrder: Int) throws -> CGImage {
        let fields: [(UInt16, Int, Bool)] = [
            (256, width, true), (257, height, true), (258, 16, false),
            (259, compression, false), (262, 1, false), (266, fillOrder, false),
            (273, 0, true), (277, 1, false), (278, height, true), (279, encoded.count, true),
            (284, 1, false), (317, predictor, false)
        ]
        var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: little ? value.littleEndian : value.bigEndian) { tiff.append(contentsOf: $0) }
        }
        append(UInt16(42))
        append(UInt32(8))
        append(UInt16(fields.count))
        let stripOffset = 8 + 2 + fields.count * 12 + 4
        for (tag, value, long) in fields {
            append(tag)
            append(UInt16(long ? 4 : 3))
            append(UInt32(1))
            if long {
                guard let word = UInt32(exactly: tag == 273 ? stripOffset : value) else {
                    throw IOError.corrupt("planar TIFF block exceeds the supported size")
                }
                append(word)
            } else {
                guard let word = UInt16(exactly: value) else { throw IOError.corrupt("invalid planar TIFF compression fields") }
                append(word)
                append(UInt16(0))
            }
        }
        append(UInt32(0))
        tiff.append(encoded)
        guard let source = CGImageSourceCreateWithData(tiff as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw IOError.corrupt("ImageIO could not decode a planar TIFF alpha block")
        }
        return image
    }
}
