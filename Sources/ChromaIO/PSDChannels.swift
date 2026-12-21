import ChromaCore
import Foundation

enum PSDChannels {
    static func decode(_ source: inout ByteReader, width: Int, height: Int, count: Int,
                       depth: Int, large: Bool) throws -> [Data] {
        try withCompositeRows(&source, width: width, height: height, count: count, depth: depth, large: large) {
            try $0(0..<height)
        }
    }

    /// The composite is in plane order, so a multi-plane ZIP stream is spooled once
    /// to allow reads of corresponding rows across planes.
    static func withCompositeRows<T>(_ source: inout ByteReader, width: Int, height: Int, count: Int,
                                     depth: Int, large: Bool, _ use: ((Range<Int>) throws -> [Data]) throws -> T) throws -> T {
        let rowBytes = Self.rowBytes(width: width, depth: depth)
        let rows = try LayerRows(&source, rowBytes: rowBytes, rows: height * count, depth: depth, large: large)
        if case .zip = rows, count > 1 {
            _ = try FileIO.rasterByteCount(width: rowBytes, height: height * count, stride: 1) // Bounds the scratch file.
            return try FileIO.withScratch { scratch in
                let rowsPerBand = max(1, (1024 * 1024) / max(1, rowBytes))
                for start in stride(from: 0, to: height * count, by: rowsPerBand) {
                    try Task.checkCancellation()
                    let range = start..<min(start + rowsPerBand, height * count)
                    try scratch.write(contentsOf: rows.decode(range, parallel: false))
                }
                return try use { range in
                    try (0..<count).map { plane in
                        try scratch.seek(toOffset: UInt64((plane * height + range.lowerBound) * rowBytes))
                        return try FileIO.readExactly(range.count * rowBytes, from: scratch)
                    }
                }
            }
        }
        return try use { range in
            try (0..<count).map { plane in
                let start = plane * height + range.lowerBound
                return try rows.decode(start..<(start + range.count), parallel: true)
            }
        }
    }

    enum LayerRows: Sendable {
        case raw(Data, rowBytes: Int)
        case packed(PackedRows)
        case zip(PSDZIP.Reader, rowBytes: Int, predictionDepth: Int?)

        init(_ source: inout ByteReader, rowBytes: Int, rows: Int, depth: Int, large: Bool) throws {
            // Callers limit the decoded raster. Rows decode in bands of at least a tile, so only a band is held.
            _ = try FileIO.rasterByteCount(width: rowBytes, height: min(rows, Tile.size), stride: 1)
            let (total, overflow) = rowBytes.multipliedReportingOverflow(by: rows)
            guard !overflow else { throw IOError.corrupt("raster dimensions exceed the supported allocation size") }
            let compression = try source.u16()
            switch compression {
            case 0: self = .raw(try source.bytes(total), rowBytes: rowBytes)
            case 1: self = .packed(try PackedRows(&source, rowBytes: rowBytes, rows: rows, large: large))
            case 2, 3:
                guard compression != 3 || [8, 16, 32].contains(depth) else {
                    throw IOError.corrupt("unsupported PSD ZIP prediction depth")
                }
                let reader = try PSDZIP.Reader(source.bytes(source.remaining), length: total)
                self = .zip(reader, rowBytes: rowBytes, predictionDepth: compression == 3 ? depth : nil)
            default:
                throw IOError.corrupt("unknown PSD channel compression \(compression)")
            }
        }

        func decode(_ rows: Range<Int>, parallel: Bool) throws -> Data {
            switch self {
            case .raw(let bytes, let rowBytes):
                let start = bytes.startIndex + rows.lowerBound * rowBytes
                return bytes[start..<(start + rows.count * rowBytes)]
            case .packed(let plane):
                return try plane.decode(rows, parallel: parallel)
            case .zip(let reader, let rowBytes, let predictionDepth):
                var data = try reader.read(offset: rows.lowerBound * rowBytes, count: rows.count * rowBytes)
                if let predictionDepth { PSDZIP.undoPrediction(&data, rowBytes: rowBytes, depth: predictionDepth) }
                return data
            }
        }
    }

    struct PackedRows: Sendable {
        let rowBytes: Int
        let packed: Data
        let starts: [Int]

        init(_ source: inout ByteReader, rowBytes: Int, rows: Int, large: Bool) throws {
            var lengths = try source.section(rows * (large ? 4 : 2))
            // A two-byte PackBits run expands to at most 128 bytes.
            guard (rowBytes * rows + 63) / 64 <= source.remaining else { throw IOError.corrupt("truncated PSD RLE channel") }
            var offsets = [0]
            offsets.reserveCapacity(rows + 1)
            for _ in 0..<rows {
                let n = try large ? lengths.u32() : lengths.u16()
                let end = offsets[offsets.count - 1] + n
                guard end <= source.remaining else { throw IOError.corrupt("truncated PSD RLE row") }
                offsets.append(end)
            }
            self.rowBytes = rowBytes
            starts = offsets
            packed = try source.bytes(offsets[rows])
        }

        func decode(_ rows: Range<Int>, parallel: Bool) throws -> Data {
            var output = Data(count: rows.count * rowBytes)
            if !output.isEmpty {
                try output.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    try packed.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
                        let input = data.bindMemory(to: UInt8.self)
                        let target = raw.bindMemory(to: UInt8.self)
                        let buffers = RLEBuffers(input: input.baseAddress!, output: target.baseAddress!)
                        let blockSize = 64
                        let blocks = (rows.count + blockSize - 1) / blockSize
                        let decodeBlock: @Sendable (Int) throws -> Void = { block in
                            let first = block * blockSize
                            for local in first..<min(first + blockSize, rows.count) {
                                let row = local + rows.lowerBound
                                try unpack(buffers.input + starts[row], end: buffers.input + starts[row + 1],
                                           into: buffers.output + local * rowBytes, count: rowBytes)
                            }
                        }
                        if parallel {
                            _ = try ParallelIO.tryCollect(count: blocks, decodeBlock)
                        } else {
                            for block in 0..<blocks { try decodeBlock(block) }
                        }
                    }
                }
            }
            return output
        }
    }

    private struct RLEBuffers: @unchecked Sendable {
        let input: UnsafePointer<UInt8>
        let output: UnsafeMutablePointer<UInt8>
    }

    private static func unpack(_ packed: UnsafePointer<UInt8>, end: UnsafePointer<UInt8>,
                               into bytes: UnsafeMutablePointer<UInt8>, count: Int) throws {
        var input = packed
        var output = bytes
        let limit = bytes + count
        while output < limit {
            guard input < end else { throw IOError.corrupt("truncated PSD RLE row") }
            let header = Int(Int8(bitPattern: input.pointee))
            input += 1
            if header >= 0 {
                let length = header + 1
                guard length <= end - input, length <= limit - output else {
                    throw IOError.corrupt("PSD RLE literal crosses a row")
                }
                output.update(from: input, count: length)
                input += length
                output += length
            } else if header > -128 {
                let length = 1 - header
                guard input < end, length <= limit - output else {
                    throw IOError.corrupt("PSD RLE run crosses a row")
                }
                memset(output, Int32(input.pointee), length)
                input += 1
                output += length
            }
        }
    }

    static func rowBytes(width: Int, depth: Int) -> Int { (width * depth + 7) / 8 }

    static func sample(_ plane: Data, at index: Int, depth: Int) -> Float {
        let i = plane.startIndex + index * (depth / 8)
        if depth == 8 { return Float(plane[i]) / 255 }
        if depth == 32 {
            let bits = plane.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)) }
            let value = Float(bitPattern: bits)
            return value.isFinite ? value : 0
        }
        return Float(UInt16(plane[i]) << 8 | UInt16(plane[i + 1])) / 65535
    }

}
