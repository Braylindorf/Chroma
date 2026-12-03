import ChromaCore
import Foundation
import zlib

/// The direct TIFF route admits only unsigned, contiguous RGB and BlackIsZero gray strips.
/// Associated alpha, separate planes, other orientations and other encodings use RasterIO.
enum Exact16TIFF {
    static func recognizes(_ data: Data) -> Bool {
        data.starts(with: [0x49, 0x49, 42, 0]) || data.starts(with: [0x4d, 0x4d, 0, 42])
    }

    static func read(_ data: Data) throws -> Document? {
        guard recognizes(data), data.count >= 8 else { return nil }
        let little = data[0] == 0x49
        func value(_ offset: Int, _ width: Int) -> Int { RasterICC.number(data, offset, width, little: little) }
        let ifd = value(4, 4)
        guard ifd >= 8, ifd <= data.count - 6 else { throw IOError.corrupt("invalid TIFF directory offset") }
        let count = value(ifd, 2)
        let next = ifd + 2 + count * 12
        guard next <= data.count - 4 else { throw IOError.corrupt("short TIFF directory") }
        guard value(next, 4) == 0 else { return nil }
        var fields: [Int: Int] = [:]
        for index in 0..<count {
            let position = ifd + 2 + index * 12
            let tag = value(position, 2)
            guard fields.updateValue(position, forKey: tag) == nil else { throw IOError.corrupt("duplicate TIFF field") }
        }
        func integers(_ tag: Int, limit: Int = 4) throws -> [Int]? {
            guard let field = fields[tag] else { return nil }
            let type = value(field + 2, 2)
            let n = value(field + 4, 4)
            guard type == 3 || type == 4, n > 0, n <= limit else { throw IOError.corrupt("invalid TIFF field \(tag)") }
            let bytes = type == 3 ? 2 : 4
            let start = n * bytes <= 4 ? field + 8 : value(field + 8, 4)
            guard start <= data.count - n * bytes else { throw IOError.corrupt("short TIFF field \(tag)") }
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
              fields[322] == nil, fields[323] == nil, fields[324] == nil, fields[325] == nil,
              ![280, 281, 301, 320, 340, 341].contains(where: { fields[$0] != nil }),
              try (integers(339).map { $0.count == channels && $0.allSatisfy { $0 == 1 } } ?? true)
        else { return nil }
        let compression = try scalar(259, default: 1)
        let predictor = try scalar(317, default: 1)
        guard [1, 8, 32946].contains(compression), predictor == 1 || (predictor == 2 && compression != 1)
        else { return nil }
        let size = try IntSize(width: scalar(256), height: scalar(257))
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else { throw IOError.corrupt("invalid TIFF dimensions") }
        let rowBytes = size.width * channels * 2
        let rowsPerStrip = min(size.height, try scalar(278, default: size.height))
        guard rowsPerStrip > 0 else { throw IOError.corrupt("invalid TIFF strip height") }
        // Raw strips can be viewed directly. ZIP uses bounded strip scratch.
        if compression != 1, rowsPerStrip * rowBytes > 64 * 1024 * 1024 { return nil }
        let strips = (size.height + rowsPerStrip - 1) / rowsPerStrip
        guard let offsets = try integers(273, limit: strips), let counts = try integers(279, limit: strips),
              offsets.count == strips, counts.count == strips else { throw IOError.corrupt("missing TIFF strips") }
        for i in 0..<strips {
            let expected = min(rowsPerStrip, size.height - i * rowsPerStrip) * rowBytes
            guard offsets[i] >= 8, offsets[i] <= data.count, counts[i] <= data.count - offsets[i],
                  compression != 1 || counts[i] == expected else { throw IOError.corrupt("invalid TIFF strip size") }
        }
        let profile = try RasterICC.read(data, container: .tiff)
        if profile == nil, fields[318] != nil || fields[319] != nil { return nil }

        var resolution = 72.0
        if let field = fields[282], value(field + 2, 2) == 5, value(field + 4, 4) == 1 {
            let location = value(field + 8, 4)
            if location <= data.count - 8 {
                let denominator = value(location + 4, 4)
                let unit = try scalar(296, default: 2)
                if denominator > 0, value(location, 4) > 0, unit == 2 || unit == 3 {
                    resolution = Double(value(location, 4)) / Double(denominator) * (unit == 3 ? 2.54 : 1)
                }
            }
        }
        var strip = Data()
        return try Exact16Rows.document(size: size, gray: gray, alpha: alpha, profile: profile, resolution: resolution,
                                        littleEndian: little) { y in
            let i = y / rowsPerStrip
            let row = y % rowsPerStrip
            if compression == 1 {
                let start = offsets[i] + row * rowBytes
                return data[start..<(start + rowBytes)]
            }
            if row == 0 {
                let expected = min(rowsPerStrip, size.height - y) * rowBytes
                strip = try inflateStrip(data, offset: offsets[i], length: counts[i], size: expected)
            }
            let start = row * rowBytes
            if predictor == 1 { return strip[start..<(start + rowBytes)] }
            var result = strip.subdata(in: start..<(start + rowBytes))
            result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for offset in stride(from: channels * 2, to: rowBytes, by: 2) {
                    let previous = bytes.loadUnaligned(fromByteOffset: offset - channels * 2, as: UInt16.self)
                    let current = bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                    let sum = little ? UInt16(littleEndian: previous) &+ UInt16(littleEndian: current)
                                     : UInt16(bigEndian: previous) &+ UInt16(bigEndian: current)
                    bytes.storeBytes(of: little ? sum.littleEndian : sum.bigEndian, toByteOffset: offset, as: UInt16.self)
                }
            }
            return result
        }
    }

    private static func inflateStrip(_ data: Data, offset: Int, length: Int, size: Int) throws -> Data {
        var result = Data(count: size)
        var bytes = uLong(size), consumed = uLong(length)
        let status = data.withUnsafeBytes { raw in
            result.withUnsafeMutableBytes { target in
                uncompress2(target.bindMemory(to: UInt8.self).baseAddress, &bytes,
                            raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: offset), &consumed)
            }
        }
        guard status == Z_OK, bytes == size, consumed == length else { throw IOError.corrupt("invalid TIFF Deflate strip") }
        return result
    }

    static func write(_ raster: RasterContent, size: IntSize, gray: Bool, profile: Data?, resolution: Double,
                      to output: FileHandle) throws {
        try writeStrips(size: size, channels: gray ? 2 : 4, depth: 16, photometric: gray ? 1 : 2,
                        profile: profile, resolution: resolution, to: output) {
            try Exact16Rows.encode(raster, size: size, gray: gray, littleEndian: false) {
                try output.write(contentsOf: $0)
            }
        }
    }

    static func writeStrips(size: IntSize, channels: Int, depth: Int, photometric: UInt16, profile: Data?,
                            resolution: Double, to output: FileHandle, pixels: () throws -> Void) throws {
        let rowBytes = size.width * channels * (depth / 8)
        let pixelBytes = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: channels * (depth / 8))
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
        let directoryOffset = 8 + pixelBytes
        var header = Data([0x4d, 0x4d, 0, 42])
        header.appendBE(UInt32(directoryOffset))
        try output.write(contentsOf: header)
        try pixels()

        struct Field {
            let tag: UInt16
            let type: UInt16
            let count: UInt32
            let value: Data
        }
        var fields: [Field] = []
        func add<T: FixedWidthInteger>(_ tag: UInt16, _ type: UInt16, _ values: [T], count: UInt32? = nil) {
            var bytes = Data()
            for value in values { bytes.appendBE(value) }
            fields.append(Field(tag: tag, type: type, count: count ?? UInt32(values.count), value: bytes))
        }
        let rows = 64
        let starts = stride(from: 0, to: size.height, by: rows)
        add(256, 4, [UInt32(size.width)])
        add(257, 4, [UInt32(size.height)])
        add(258, 3, [UInt16](repeating: UInt16(depth), count: channels))
        add(259, 3, [UInt16(1)])
        add(262, 3, [photometric])
        add(273, 4, starts.map { UInt32(8 + $0 * rowBytes) })
        add(274, 3, [UInt16(1)])
        add(277, 3, [UInt16(channels)])
        add(278, 4, [UInt32(rows)])
        add(279, 4, starts.map { UInt32(min(rows, size.height - $0) * rowBytes) })
        let dpi = resolution.isFinite && resolution > 0 ? resolution : 72
        let numerator = UInt32((clamp(dpi, 0.001, Double(UInt32.max) / 1000) * 1000).rounded())
        add(282, 5, [numerator, 1000], count: 1)
        add(283, 5, [numerator, 1000], count: 1)
        add(284, 3, [UInt16(1)])
        add(296, 3, [UInt16(2)])
        add(338, 3, [UInt16(2)])
        add(339, 3, [UInt16](repeating: 1, count: channels))
        if let profile {
            fields.append(Field(tag: 34675, type: 7, count: UInt32(profile.count), value: profile))
        }

        var directory = Data()
        var payload = Data()
        let start = directoryOffset + 2 + fields.count * 12 + 4
        directory.appendBE(UInt16(fields.count))
        for field in fields {
            directory.appendBE(field.tag)
            directory.appendBE(field.type)
            directory.appendBE(field.count)
            if field.value.count <= 4 {
                directory.append(field.value)
                directory.append(contentsOf: repeatElement(0, count: 4 - field.value.count))
            } else {
                directory.appendBE(UInt32(start + payload.count))
                payload.append(field.value)
                if !payload.count.isMultiple(of: 2) { payload.append(0) }
            }
        }
        directory.appendBE(UInt32(0))
        try output.write(contentsOf: directory)
        try output.write(contentsOf: payload)
    }
}
