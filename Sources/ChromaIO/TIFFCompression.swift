import Compression
import Foundation
import zlib

/// Lossless compression for TIFF exports.
public enum TIFFCompression: String, CaseIterable, Codable, Sendable {
    case none, lzw, zip

    /// The compression selected for new exports and preferences without a saved choice.
    public static let defaultChoice: Self = .lzw

    public var displayName: String {
        switch self {
        case .none: "None"
        case .lzw: "LZW"
        case .zip: "ZIP (Deflate)"
        }
    }

    var tag: UInt16 {
        switch self {
        case .none: 1
        case .lzw: 5
        case .zip: 8
        }
    }

    func maximumEncodedBytes(_ input: Int) -> Int {
        switch self {
        case .none: input
        case .lzw: input * 2 + 8
        case .zip: Int(compressBound(uLong(input)))
        }
    }

    func encode(_ bytes: Data) throws -> Data {
        switch self {
        case .none: return bytes
        case .lzw: return TIFFLZW.encode(bytes)
        case .zip:
            guard let deflate = FileIO.compress(bytes, algorithm: COMPRESSION_ZLIB,
                                                capacity: maximumEncodedBytes(bytes.count)) else {
                throw IOError.writeFailed("could not compress the TIFF strip")
            }
            // Compression produces raw DEFLATE. TIFF compression 8 carries an RFC 1950 zlib stream.
            var wrapped = Data([0x78, 0x9c])
            wrapped.append(deflate)
            let checksum = bytes.withUnsafeBytes { raw in
                adler32(1, raw.bindMemory(to: UInt8.self).baseAddress, UInt32(raw.count))
            }
            wrapped.appendBE(UInt32(checksum))
            return wrapped
        }
    }

    /// The block's first `size` bytes. Some writers pad a block or leave out its end code, which a full block doesn't need.
    static func decode(_ bytes: Data, tag: Int, size: Int) throws -> Data {
        switch tag {
        case 1:
            guard bytes.count >= size else { throw IOError.corrupt("invalid TIFF block size") }
            return bytes.prefix(size)
        case 5: return try TIFFLZW.decode(bytes, size: size)
        default:
            var result = Data(count: size)
            var written = uLong(size), consumed = uLong(bytes.count)
            let status = bytes.withUnsafeBytes { raw in
                result.withUnsafeMutableBytes { target in
                    uncompress2(target.bindMemory(to: UInt8.self).baseAddress, &written,
                                raw.bindMemory(to: UInt8.self).baseAddress, &consumed)
                }
            }
            guard status == Z_OK, written == size else {
                throw IOError.corrupt("invalid TIFF Deflate block")
            }
            return result
        }
    }

    static func horizontal(_ bytes: inout Data, width: Int, channels: Int, depth: Int, undo: Bool,
                           littleEndian: Bool = false) {
        let samples = width * channels
        guard samples > channels else { return }
        bytes.withUnsafeMutableBytes { raw in
            if depth == 8 {
                let words = raw.bindMemory(to: UInt8.self)
                for row in stride(from: 0, to: words.count, by: samples) {
                    let first = row + channels, last = row + samples - 1
                    if undo {
                        for i in first...last { words[i] &+= words[i - channels] }
                    } else {
                        for i in stride(from: last, through: first, by: -1) { words[i] &-= words[i - channels] }
                    }
                }
            } else {
                let words = raw.bindMemory(to: UInt16.self)
                for row in stride(from: 0, to: words.count, by: samples) {
                    let first = row + channels, last = row + samples - 1
                    if undo {
                        for i in first...last {
                            if littleEndian { words[i] &+= words[i - channels] }
                            else { words[i] = (words[i].byteSwapped &+ words[i - channels].byteSwapped).byteSwapped }
                        }
                    } else {
                        for i in stride(from: last, through: first, by: -1) {
                            if littleEndian { words[i] &-= words[i - channels] }
                            else { words[i] = (words[i].byteSwapped &- words[i - channels].byteSwapped).byteSwapped }
                        }
                    }
                }
            }
        }
    }
}

// TIFF 6.0 section 13. Codes run most significant bit first, independently of the TIFF byte order.
enum TIFFLZW {
    private static let clear = 256
    private static let end = 257
    private static let firstEntry = 258

    static func encode(_ bytes: Data) -> Data {
        // Each input byte contributes at most one 12-bit code, plus dictionary resets.
        var output = Data(count: TIFFCompression.lzw.maximumEncodedBytes(bytes.count))
        let written = output.withUnsafeMutableBytes { target in
            bytes.withUnsafeBytes { source in
                let input = source.bindMemory(to: UInt8.self)
                let result = target.bindMemory(to: UInt8.self)
                var count = 0, pending = 0, bits = 0, width = 9, next = firstEntry
                func put(_ code: Int) {
                    pending = (pending << width) | code
                    bits += width
                    while bits >= 8 {
                        bits -= 8
                        result[count] = UInt8(truncatingIfNeeded: pending >> bits)
                        count += 1
                    }
                    pending &= (1 << bits) - 1
                }

                put(clear)
                if let first = input.first {
                    // Pack the 20-bit (prefix, byte) key and its 12-bit code into each slot.
                    // A reset clears the table, whose load stays below 50 percent.
                    let capacity = 8192
                    withUnsafeTemporaryAllocation(of: UInt32.self, capacity: capacity) { table in
                        table.initialize(repeating: 0)
                        var prefix = Int(first)
                        for byte in input.dropFirst() {
                            let key = UInt32(prefix << 8) | UInt32(byte)
                            var index = Int((key &* 2_654_435_761) >> 19)
                            while table[index] != 0, table[index] >> 12 != key {
                                index = (index + 1) & (capacity - 1)
                            }
                            let match = table[index]
                            if match != 0 {
                                prefix = Int(match & 4095)
                                continue
                            }
                            put(prefix)
                            table[index] = key << 12 | UInt32(next)
                            next += 1
                            if next == 4095 {
                                put(clear)
                                table.update(repeating: 0)
                                next = firstEntry
                                width = 9
                            } else if next == 1 << width {
                                width += 1
                            }
                            prefix = Int(byte)
                        }
                        put(prefix)
                        // The final data code can move the decoder to the next code width.
                        if width < 12, next == (1 << width) - 1 { width += 1 }
                    }
                }
                put(end)
                if bits > 0 {
                    result[count] = UInt8(pending << (8 - bits))
                    count += 1
                }
                return count
            }
        }
        output.count = written
        return output
    }

    static func decode(_ bytes: Data, size: Int) throws -> Data {
        let invalid = IOError.corrupt("invalid TIFF LZW block")
        var output = Data(count: size)
        return try bytes.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { target in
                let input = source.bindMemory(to: UInt8.self)
                let result = target.bindMemory(to: UInt8.self)
                var cursor = 0, pending = 0, bits = 0, width = 9
                var written = 0, next = firstEntry
                var previous: Int?
                var prefixes = [Int](repeating: 0, count: 4096)
                var suffixes = [UInt8](repeating: 0, count: 4096)
                var stack: [UInt8] = []
                stack.reserveCapacity(4096)
                func get() throws -> Int {
                    while bits < width {
                        guard cursor < input.count else { throw invalid }
                        pending = (pending << 8) | Int(input[cursor])
                        bits += 8
                        cursor += 1
                    }
                    bits -= width
                    let code = pending >> bits
                    pending &= (1 << bits) - 1
                    return code
                }

                guard try get() == clear else { throw invalid }
                while written < size {
                    let code = try get()
                    guard code != end else { throw invalid }
                    if code == clear {
                        width = 9
                        next = firstEntry
                        previous = nil
                        continue
                    }
                    let repeatsFirst = code == next
                    guard code < next || (repeatsFirst && previous != nil && next < 4096),
                          previous != nil || code < 256 else { throw invalid }
                    var prefix = repeatsFirst ? (previous ?? 0) : code
                    stack.removeAll(keepingCapacity: true)
                    while prefix >= firstEntry {
                        stack.append(suffixes[prefix])
                        prefix = prefixes[prefix]
                    }
                    let first = UInt8(prefix)
                    stack.append(first)
                    guard stack.count + (repeatsFirst ? 1 : 0) <= size - written else { throw invalid }
                    for byte in stack.reversed() {
                        result[written] = byte
                        written += 1
                    }
                    if repeatsFirst {
                        result[written] = first
                        written += 1
                    }
                    if let previous, next < 4096 {
                        prefixes[next] = previous
                        suffixes[next] = first
                        next += 1
                        if width < 12, next == (1 << width) - 1 { width += 1 }
                    }
                    previous = code
                }
            }
            return output
        }
    }
}
