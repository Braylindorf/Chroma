import ChromaCore
import Compression
import Foundation

enum PSDChannels {
    static func decode(_ source: inout ByteReader, width: Int, height: Int, count: Int,
                       depth: Int, large: Bool, parallel: Bool = true) throws -> [Data] {
        let rowBytes = Self.rowBytes(width: width, depth: depth)
        let total = try FileIO.rasterByteCount(width: rowBytes, height: height, stride: count)
        let compression = try source.u16()
        switch compression {
        case 0:
            return try (0..<count).map { _ in try source.bytes(rowBytes * height) }
        case 1:
            let rowCount = height * count
            let packed = try PackedRows(&source, rowBytes: rowBytes, rows: rowCount, large: large)
            return try planes(in: packed.decode(0..<rowCount, parallel: parallel), count: count, planeBytes: rowBytes * height)
        case 2, 3:
            let compressed = try source.bytes(source.remaining)
            var bytes = try unzip(compressed, length: total)
            if compression == 3 {
                guard depth != 1 else { throw IOError.corrupt("unsupported ZIP prediction for bitmap PSD") }
                undoPrediction(&bytes, width: width, rows: height * count, depth: depth)
            }
            return planes(in: bytes, count: count, planeBytes: rowBytes * height)
        default:
            throw IOError.corrupt("unknown PSD channel compression \(compression)")
        }
    }

    enum LayerRows: Sendable {
        case raw(Data, rowBytes: Int)
        case packed(PackedRows)

        init?(_ input: ByteReader, rowBytes: Int, rows: Int, large: Bool) throws {
            var source = input
            let total = try FileIO.rasterByteCount(width: rowBytes, height: rows, stride: 1)
            switch try source.u16() {
            case 0: self = .raw(try source.bytes(total), rowBytes: rowBytes)
            case 1: self = .packed(try PackedRows(&source, rowBytes: rowBytes, rows: rows, large: large))
            default: return nil
            }
        }

        func decode(_ rows: Range<Int>, parallel: Bool) throws -> Data {
            switch self {
            case .raw(let bytes, let rowBytes):
                let start = bytes.startIndex + rows.lowerBound * rowBytes
                return bytes[start..<(start + rows.count * rowBytes)]
            case .packed(let plane):
                return try plane.decode(rows, parallel: parallel)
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

    private static func planes(in bytes: Data, count: Int, planeBytes: Int) -> [Data] {
        (0..<count).map { plane in
            let start = plane * planeBytes
            return bytes[start..<(start + planeBytes)]
        }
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

    private static func unzip(_ data: Data, length: Int) throws -> Data {
        var header = ByteReader(data)
        let cmf = Int(try header.u8())
        let flags = Int(try header.u8())
        guard cmf & 15 == 8, cmf >> 4 <= 7, (cmf * 256 + flags) % 31 == 0, flags & 32 == 0,
              header.remaining >= 5 else {
            throw IOError.corrupt("invalid PSD ZIP header")
        }
        let payload = try header.bytes(header.remaining - 4)
        let checksum = try header.u32()
        // Apple Compression's ZLIB codec takes the raw DEFLATE payload.
        let output = try FileIO.inflate(payload, length: length, algorithm: COMPRESSION_ZLIB)
        var a = 1
        var b = 0
        for byte in output {
            a = (a + Int(byte)) % 65521
            b = (b + a) % 65521
        }
        guard b << 16 | a == checksum else { throw IOError.corrupt("invalid PSD ZIP checksum") }
        return output
    }

    private static func undoPrediction(_ data: inout Data, width: Int, rows: Int, depth: Int) {
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for row in 0..<rows {
                if depth == 32 {
                    let start = row * width * 4
                    let row = bytes.baseAddress! + start
                    for i in 1..<(width * 4) { row[i] &+= row[i - 1] }
                    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: width * 4) { plane in
                        let source = plane.baseAddress!
                        source.initialize(from: row, count: width * 4)
                        for x in 0..<width {
                            for byte in 0..<4 { row[x * 4 + byte] = source[byte * width + x] }
                        }
                    }
                } else if depth == 8 {
                    let start = row * width
                    for x in 1..<max(1, width) { bytes[start + x] &+= bytes[start + x - 1] }
                } else {
                    let start = row * width * 2
                    for x in 1..<max(1, width) {
                        let i = start + x * 2
                        let last = UInt16(bytes[i - 2]) << 8 | UInt16(bytes[i - 1])
                        let delta = UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
                        let value = last &+ delta
                        bytes[i] = UInt8(value >> 8)
                        bytes[i + 1] = UInt8(truncatingIfNeeded: value)
                    }
                }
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
