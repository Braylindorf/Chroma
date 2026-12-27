import ChromaCore
import Foundation

/// Streams PackBits row blocks in plane order, then backpatches the row sizes.
enum PSDChannelWriter {
    typealias FillRow = @Sendable (Int, Int, UnsafeMutableRawBufferPointer) -> Void
    struct Block: Sendable {
        var lengths: [Int]
        var bytes: Data
    }

    private struct TryLegacyEncoding: Error {}

    static func writeLayer(to file: FileHandle, rowBytes: Int, rows: Int, depth: Int, large: Bool,
                           fillRow: @escaping FillRow) throws -> Int {
        if depth >= 16, rowBytes > 0, rows > 0 {
            let start = try file.offset()
            let rle = usesRLE(rowBytes: rowBytes, large: large)
            var legacySize = 2 + rows * (rle ? (large ? 4 : 2) : rowBytes)
            var writer = PSDZIP.Writer()
            // ZIP is speculative. A shorter PackBits channel can still fit.
            let limit = large ? UInt64.max : DocumentIO.psdByteLimit
            try PSDSizeLimit.check(start + 2, large: large)
            if start + UInt64(PSDZIP.Writer.overhead) > limit {
                return try write(to: file, rowBytes: rowBytes, rows: rows, count: 1, large: large, fillRow: fillRow)
            }
            try file.write(contentsOf: PSDZIP.Writer.header)
            do {
                try zipBlocks(rows: rows, rowBytes: rowBytes, depth: depth, count: 1,
                              measureRLE: rle, fillRow: fillRow) { _, block, packedSize in
                    legacySize += packedSize
                    let zipSize = PSDZIP.Writer.overhead + writer.payloadCount + block.bytes.count
                    if start + UInt64(zipSize) > limit {
                        guard start + UInt64(legacySize) <= limit else { throw PSDSizeLimit.bytes }
                        throw TryLegacyEncoding()
                    }
                    try writer.append(block, to: file)
                }
                let size = PSDZIP.Writer.overhead + writer.payloadCount
                if size <= legacySize {
                    try file.write(contentsOf: writer.trailer)
                    return size
                }
            } catch is TryLegacyEncoding {
                // The alternate encoding may still fit. Its own block checks decide.
            }
            // Layer channels are appended to the save transaction. Remove the speculative ZIP.
            try file.truncate(atOffset: start)
            try file.seek(toOffset: start)
        }
        return try write(to: file, rowBytes: rowBytes, rows: rows, count: 1, large: large, fillRow: fillRow)
    }

    static func zipBlocks(rows: Int, rowBytes: Int, depth: Int, count: Int, measureRLE: Bool,
                          fillRow: FillRow, consume: (Int, PSDZIP.Block, Int) throws -> Void) throws {
        let rowsPerBlock = max(1, min(64, (256 * 1024) / rowBytes))
        let blocksPerPlane = (rows + rowsPerBlock - 1) / rowsPerBlock
        let blockCount = count * blocksPerPlane
        // One wide row may exceed the usual block size. Bound the whole batch in that case.
        let batch = max(1, min(48, (64 << 20) / max(1, rowBytes * rowsPerBlock)))
        for firstBlock in stride(from: 0, to: blockCount, by: batch) {
            try Task.checkCancellation()
            let blocks = try ParallelIO.tryCollect(count: min(batch, blockCount - firstBlock)) { index in
                let block = firstBlock + index
                let plane = block / blocksPerPlane
                let start = (block % blocksPerPlane) * rowsPerBlock
                let end = min(start + rowsPerBlock, rows)
                var input = Data(count: (end - start) * rowBytes)
                var packedSize = 0
                input.withUnsafeMutableBytes { buffer in
                    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: depth == 32 ? rowBytes : 0) { scratch in
                        for y in start..<end {
                            let offset = (y - start) * rowBytes
                            let row = UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + rowBytes)])
                            fillRow(plane, y, row)
                            if measureRLE {
                                packedSize += pack(row.bindMemory(to: UInt8.self).baseAddress!, length: rowBytes, into: nil)
                            }
                            PSDZIP.predict(row, depth: depth, scratch: scratch)
                        }
                    }
                }
                return (plane, try PSDZIP.encode(input), packedSize)
            }
            for (plane, block, size) in blocks { try consume(plane, block, size) }
        }
    }

    static func write(to file: FileHandle, rowBytes: Int, rows: Int, count: Int, large: Bool,
                      fillRow: @escaping FillRow) throws -> Int {
        let maxPacked = rowBytes + (rowBytes + 127) / 128
        let raw = rows == 0 || rowBytes == 0 || !usesRLE(rowBytes: rowBytes, large: large)
        let start = try file.offset()
        let lengthBytes = large ? 4 : 2
        var header = Data()
        header.appendBE(UInt16(raw ? 0 : 1))
        let rowCount = rowBytes == 0 ? 0 : count * rows
        if !raw { header.append(Data(count: rowCount * lengthBytes)) }
        let limit = large ? UInt64.max : DocumentIO.psdByteLimit
        let minimum = header.count + (raw ? rowBytes * rowCount : 0)
        guard start + UInt64(minimum) <= limit else { throw PSDSizeLimit.bytes }
        try file.write(contentsOf: header)
        guard rowCount > 0 else { return header.count }

        let rowsPerBlock = max(1, min(64, (256 * 1024) / maxPacked))
        let blockCount = (rowCount + rowsPerBlock - 1) / rowsPerBlock
        var table = Data(capacity: raw ? 0 : rowCount * lengthBytes)
        var payloadSize = 0
        let batch = max(1, min(48, (64 << 20) / (maxPacked * rowsPerBlock)))
        for firstBlock in stride(from: 0, to: blockCount, by: batch) {
            let blocks = ParallelIO.collect(count: min(batch, blockCount - firstBlock)) { index in
                let firstRow = (firstBlock + index) * rowsPerBlock
                let end = min(firstRow + rowsPerBlock, rowCount)
                return encode(rows: firstRow..<end, rowsInPlane: rows, rowBytes: rowBytes,
                              maxPacked: maxPacked, raw: raw, fillRow: fillRow)
            }
            for block in blocks {
                for length in block.lengths {
                    if large { table.appendBE(UInt32(length)) }
                    else { table.appendBE(UInt16(length)) }
                }
                payloadSize += block.bytes.count
                guard start + UInt64(header.count + payloadSize) <= limit else { throw PSDSizeLimit.bytes }
                try file.write(contentsOf: block.bytes)
            }
        }
        let size = header.count + payloadSize
        if !raw {
            try file.seek(toOffset: start + 2)
            try file.write(contentsOf: table)
            try file.seek(toOffset: start + UInt64(size))
        }
        return size
    }

    /// Packs one band independently in each plane. The caller streams the blocks
    /// into plane order and writes a single row table for the whole image.
    static func encodeBand(rows: Int, rowBytes: Int, count: Int, large: Bool, fillRow: FillRow) -> [[Block]] {
        let maxPacked = rowBytes + (rowBytes + 127) / 128
        let raw = !usesRLE(rowBytes: rowBytes, large: large)
        let rowsPerBlock = max(1, min(64, (256 * 1024) / maxPacked))
        let blocksPerPlane = (rows + rowsPerBlock - 1) / rowsPerBlock
        let blocks = ParallelIO.collect(count: count * blocksPerPlane) { block in
            let plane = block / blocksPerPlane
            let firstRow = (block % blocksPerPlane) * rowsPerBlock
            let start = plane * rows + firstRow
            let end = plane * rows + min(firstRow + rowsPerBlock, rows)
            return encode(rows: start..<end, rowsInPlane: rows, rowBytes: rowBytes,
                          maxPacked: maxPacked, raw: raw, fillRow: fillRow)
        }
        return (0..<count).map { Array(blocks[($0 * blocksPerPlane)..<(($0 + 1) * blocksPerPlane)]) }
    }

    static func usesRLE(rowBytes: Int, large: Bool) -> Bool {
        large || rowBytes + (rowBytes + 127) / 128 <= Int(UInt16.max)
    }

    private static func encode(rows: Range<Int>, rowsInPlane: Int, rowBytes: Int, maxPacked: Int, raw: Bool,
                               fillRow: FillRow) -> Block {
        var block = Block(lengths: [], bytes: Data(count: rows.count * (raw ? rowBytes : maxPacked)))
        var cursor = 0
        block.bytes.withUnsafeMutableBytes { dest in
            let output = dest.bindMemory(to: UInt8.self).baseAddress!
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: raw ? 0 : rowBytes) { row in
                for i in rows {
                    let plane = i / rowsInPlane
                    let y = i % rowsInPlane
                    if raw {
                        fillRow(plane, y, UnsafeMutableRawBufferPointer(start: output + cursor, count: rowBytes))
                        cursor += rowBytes
                    } else {
                        fillRow(plane, y, UnsafeMutableRawBufferPointer(row))
                        let length = pack(row.baseAddress!, length: rowBytes, into: output + cursor)
                        block.lengths.append(length)
                        cursor += length
                    }
                }
            }
        }
        block.bytes.count = cursor
        return block
    }

    @inline(__always)
    private static func pack(_ input: UnsafePointer<UInt8>, length: Int, into output: UnsafeMutablePointer<UInt8>?) -> Int {
        var i = 0
        var written = 0
        while i < length {
            let value = input[i]
            let end = min(i + 128, length)
            if i + 2 < end, value == input[i + 1], value == input[i + 2] {
                var next = i + 3
                while next < end, input[next] == value { next += 1 }
                output?[written] = UInt8(257 - (next - i))
                output?[written + 1] = value
                written += 2
                i = next
            } else {
                let start = i
                i += 1
                while i < end {
                    if i + 2 < length, input[i] == input[i + 1], input[i] == input[i + 2] { break }
                    i += 1
                }
                let count = i - start
                if let output {
                    output[written] = UInt8(count - 1)
                    (output + written + 1).update(from: input + start, count: count)
                }
                written += count + 1
            }
        }
        return written
    }
}
