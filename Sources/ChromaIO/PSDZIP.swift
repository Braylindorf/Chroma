import Foundation
import zlib

enum PSDZIP {
    struct Block: Sendable {
        let bytes: Data
        let checksum: UInt
        let expandedCount: Int
    }

    /// Each block starts with an empty DEFLATE window and ends on a byte boundary.
    /// One wrapper and a combined checksum turn the ordered blocks into a single zlib stream.
    struct Writer {
        static let header = Data([0, 3, 0x78, 0x01])
        static let overhead = header.count + 6

        private var checksum: UInt = 1
        private(set) var payloadCount = 0

        mutating func append(_ block: Block, to file: FileHandle) throws {
            try file.write(contentsOf: block.bytes)
            checksum = adler32_combine(checksum, block.checksum, block.expandedCount)
            payloadCount += block.bytes.count
        }

        var trailer: Data {
            var bytes = Data([0x03, 0x00]) // Empty final DEFLATE block.
            bytes.appendBE(UInt32(checksum))
            return bytes
        }
    }

    static func encode(_ input: Data) throws -> Block {
        var stream = z_stream()
        // Prediction creates runs of equal deltas. Restrict match searches to runs for faster saves.
        guard deflateInit2_(&stream, Z_BEST_SPEED, Z_DEFLATED, -MAX_WBITS, 8, Z_RLE,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw IOError.writeFailed("could not initialize PSD ZIP compression")
        }
        defer { deflateEnd(&stream) }
        // deflateBound bounds a finished stream. Allow a separate sync flush marker.
        var bytes = Data(count: Int(deflateBound(&stream, UInt(input.count))) + 8)
        let checksum = try input.withUnsafeBytes { input in
            try bytes.withUnsafeMutableBytes { output in
                let source = input.bindMemory(to: UInt8.self).baseAddress!
                stream.next_in = UnsafeMutablePointer(mutating: source)
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(output.count)
                guard deflate(&stream, Z_SYNC_FLUSH) == Z_OK, stream.avail_in == 0, stream.avail_out > 0 else {
                    throw IOError.writeFailed("could not compress PSD ZIP block")
                }
                return adler32(1, source, UInt32(input.count))
            }
        }
        bytes.count = Int(stream.total_out)
        return Block(bytes: bytes, checksum: checksum, expandedCount: input.count)
    }

    // Each channel owns its inflater. A band's parallel jobs use distinct inflaters and join
    // before the next band is submitted. The inflater is never copied or shared between readers.
    final class Reader: @unchecked Sendable {
        private let storage: UnsafeMutablePointer<z_stream>
        private let data: Data
        private let length: Int
        private var consumed = 0
        private var produced = 0
        private var finished = false

        init(_ data: Data, length: Int) throws {
            guard length > 0, data.count >= 7 else { throw IOError.corrupt("invalid PSD ZIP length") }
            self.data = data
            self.length = length
            // zlib keeps the stream address in its state across calls.
            let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
            stream.initialize(to: z_stream())
            guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                stream.deinitialize(count: 1)
                stream.deallocate()
                throw IOError.corrupt("could not initialize PSD ZIP decompression")
            }
            storage = stream
        }

        deinit {
            inflateEnd(storage)
            storage.deinitialize(count: 1)
            storage.deallocate()
        }

        func read(offset: Int, count: Int) throws -> Data {
            precondition(offset == produced && count <= length - produced)
            var bytes = Data(count: count)
            try bytes.withUnsafeMutableBytes { output in
                try pump(output)
                guard storage.pointee.avail_out == 0 else { throw IOError.corrupt("truncated PSD ZIP pixels") }
            }
            produced += count
            if produced == length {
                if !finished {
                    var extra: UInt8 = 0
                    try withUnsafeMutableBytes(of: &extra) { try pump($0) }
                    guard storage.pointee.avail_out == 1 else { throw IOError.corrupt("excess PSD ZIP pixels") }
                }
                guard finished, consumed == data.count else { throw IOError.corrupt("invalid PSD ZIP stream length") }
            } else if finished {
                throw IOError.corrupt("truncated PSD ZIP pixels")
            }
            return bytes
        }

        private func pump(_ output: UnsafeMutableRawBufferPointer) throws {
            try data.withUnsafeBytes { input in
                storage.pointee.next_out = output.bindMemory(to: UInt8.self).baseAddress
                storage.pointee.avail_out = UInt32(output.count)
                defer {
                    storage.pointee.next_in = nil
                    storage.pointee.next_out = nil
                }
                repeat {
                    let offered = UInt32(clamping: input.count - consumed)
                    storage.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress! + consumed)
                    storage.pointee.avail_in = offered
                    let status = inflate(storage, Z_NO_FLUSH)
                    consumed += Int(offered - storage.pointee.avail_in)
                    if status == Z_STREAM_END {
                        finished = true
                        return
                    }
                    guard status == Z_OK else { throw IOError.corrupt("invalid or truncated PSD ZIP stream") }
                } while storage.pointee.avail_out > 0
            }
        }
    }

    static func predict(_ row: UnsafeMutableRawBufferPointer, depth: Int, scratch: UnsafeMutableBufferPointer<UInt8>) {
        if depth == 16 {
            let words = row.bindMemory(to: UInt16.self)
            var previous: UInt16 = 0
            for i in words.indices {
                let value = UInt16(bigEndian: words[i])
                words[i] = (value &- previous).bigEndian
                previous = value
            }
        } else {
            let width = row.count / 4
            let bytes = row.bindMemory(to: UInt8.self)
            var previous: UInt8 = 0
            for plane in 0..<4 {
                for x in 0..<width {
                    let value = bytes[x * 4 + plane]
                    scratch[plane * width + x] = value &- previous
                    previous = value
                }
            }
            row.copyMemory(from: UnsafeRawBufferPointer(scratch))
        }
    }

    static func undoPrediction(_ data: inout Data, rowBytes: Int, depth: Int) {
        data.withUnsafeMutableBytes { raw in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: depth == 32 ? rowBytes : 0) { scratch in
                for start in stride(from: 0, to: raw.count, by: rowBytes) {
                    let row = UnsafeMutableRawBufferPointer(rebasing: raw[start..<(start + rowBytes)])
                    if depth == 16 {
                        let words = row.bindMemory(to: UInt16.self)
                        var value: UInt16 = 0
                        for i in words.indices {
                            value &+= UInt16(bigEndian: words[i])
                            words[i] = value.bigEndian
                        }
                    } else {
                        let bytes = row.bindMemory(to: UInt8.self)
                        var value: UInt8 = 0
                        if depth == 8 {
                            for i in bytes.indices {
                                value &+= bytes[i]
                                bytes[i] = value
                            }
                        } else {
                            let width = rowBytes / 4
                            for plane in 0..<4 {
                                for x in 0..<width {
                                    value &+= bytes[plane * width + x]
                                    scratch[x * 4 + plane] = value
                                }
                            }
                            row.copyMemory(from: UnsafeRawBufferPointer(scratch))
                        }
                    }
                }
            }
        }
    }
}
