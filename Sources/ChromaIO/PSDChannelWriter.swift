import ChromaCore
import Foundation

/// Streams PackBits row blocks in plane order, then backpatches the row sizes.
enum PSDChannelWriter {
    typealias FillRow = @Sendable (Int, Int, UnsafeMutableRawBufferPointer) -> Void
    struct Block: Sendable {
        var lengths: [Int]
        var bytes: Data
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
        try file.write(contentsOf: header)
        guard rowCount > 0 else { return header.count }

        let rowsPerBlock = max(1, min(64, (256 * 1024) / maxPacked))
        let blockCount = (rowCount + rowsPerBlock - 1) / rowsPerBlock
        var table = Data(capacity: raw ? 0 : rowCount * lengthBytes)
        var payloadSize = 0
        let batch = 48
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
                try file.write(contentsOf: block.bytes)
                payloadSize += block.bytes.count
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

    private static func pack(_ input: UnsafePointer<UInt8>, length: Int, into output: UnsafeMutablePointer<UInt8>) -> Int {
        var i = 0
        var written = 0
        while i < length {
            let value = input[i]
            let end = min(i + 128, length)
            if i + 2 < end, value == input[i + 1], value == input[i + 2] {
                var next = i + 3
                while next < end, input[next] == value { next += 1 }
                output[written] = UInt8(257 - (next - i))
                output[written + 1] = value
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
                output[written] = UInt8(count - 1)
                (output + written + 1).update(from: input + start, count: count)
                written += count + 1
            }
        }
        return written
    }
}
