import ChromaCore
import Foundation

/// Classic TIFF with contiguous, big-endian samples. A strip is at most 64 rows or approximately 1 MiB.
enum TIFFStripWriter {
    typealias Emit = (Data, Bool) throws -> Void

    static func write(size: IntSize, colors: Int, alpha: Bool?, depth: Int, photometric: UInt16,
                      profile: Data?, resolution: Double, compression: TIFFCompression, xmpPacket: Data? = nil, to url: URL,
                      pixels: (Emit) throws -> Void) throws {
        // When coverage is unknown, size the file for the alpha-bearing result.
        let inputChannels = colors + (alpha == false ? 0 : 1)
        let plan = try plan(size: size, channels: inputChannels, depth: depth,
                            profileSize: (profile?.count ?? 0) + (xmpPacket?.count ?? 0), compression: compression)
        let predictor = compression != .none && (depth == 8 || depth == 16)
        let sampleBytes = depth / 8
        try FileIO.atomically(to: url, format: .tiff, withTemporaryURL: { output, temporary in
            try output.write(contentsOf: Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 0]))
            var strips: [(offset: UInt32, length: UInt32)] = []
            var pending = Data()
            pending.reserveCapacity(plan.rowBytes * plan.rows)
            var rowsWritten = 0
            var hasAlpha = alpha == true
            let batchLimit = compression == .none ? 1 : ParallelIO.workers
            var batch: [Data] = []

            func writeBatch(channels: Int) throws {
                guard !batch.isEmpty else { return }
                try Task.checkCancellation()
                let encoded = try ParallelIO.tryCollect(count: batch.count) { [batch] index in
                    var bytes = batch[index]
                    if predictor {
                        TIFFCompression.horizontal(&bytes, width: size.width, channels: channels, depth: depth, undo: false)
                    }
                    return try compression.encode(bytes)
                }
                batch.removeAll(keepingCapacity: true)
                // The file and its offset table follow input order, regardless of worker completion order.
                for strip in encoded {
                    guard let offset = UInt32(exactly: try output.offset()), let length = UInt32(exactly: strip.count),
                          UInt64(offset) + UInt64(length) <= UInt64(UInt32.max) else { throw tooLarge }
                    strips.append((offset, length))
                    try output.write(contentsOf: strip)
                }
            }

            func queueStrip(_ bytes: Data, channels: Int) throws {
                batch.append(bytes)
                // Start streaming as soon as the first strip is ready, even on a tall, narrow export.
                if strips.isEmpty || batch.count == batchLimit { try writeBatch(channels: channels) }
            }

            func promoteOpaquePrefix() throws {
                try writeBatch(channels: colors)
                guard !strips.isEmpty else { return }
                // The composite is serial. Repack only the completed opaque strips if a later
                // band reveals transparency, without rendering the prefix again or retaining it in memory.
                try FileIO.withScratch { scratch in
                    let reader = try FileHandle(forReadingFrom: temporary)
                    defer { try? reader.close() }
                    try reader.seek(toOffset: 8)
                    var remaining = try output.offset() - 8
                    while remaining > 0 {
                        let bytes = try FileIO.readExactly(min(Int(remaining), 1 << 20), from: reader)
                        try scratch.write(contentsOf: bytes)
                        remaining -= UInt64(bytes.count)
                    }
                    try scratch.seek(toOffset: 0)
                    try output.truncate(atOffset: 8)
                    try output.seek(toOffset: 8)
                    let prefix = strips
                    strips.removeAll(keepingCapacity: true)
                    for strip in prefix {
                        try Task.checkCancellation()
                        let encoded = try FileIO.readExactly(Int(strip.length), from: scratch)
                        let pixels = plan.rows * size.width
                        var bytes = try TIFFCompression.decode(encoded, tag: Int(compression.tag),
                                                               size: pixels * colors * sampleBytes)
                        if predictor {
                            TIFFCompression.horizontal(&bytes, width: size.width, channels: colors, depth: depth, undo: true)
                        }
                        let fullAlpha = depth == 32 ? Data([0x3f, 0x80, 0, 0]) : Data(repeating: 255, count: sampleBytes)
                        var restored = Data(count: pixels * inputChannels * sampleBytes)
                        copyColors(bytes, into: &restored, colors: colors * sampleBytes,
                                   sourceStride: colors * sampleBytes, targetStride: inputChannels * sampleBytes)
                        restored.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                            for i in 0..<pixels {
                                let offset = (i * inputChannels + colors) * sampleBytes
                                for byte in 0..<sampleBytes { raw[offset + byte] = fullAlpha[byte] }
                            }
                        }
                        try queueStrip(restored, channels: inputChannels)
                    }
                }
            }

            func flush() throws {
                let rows = pending.count / plan.rowBytes
                let channels = hasAlpha ? inputChannels : colors
                if channels == inputChannels {
                    try queueStrip(pending, channels: channels)
                } else {
                    var compact = Data(count: rows * size.width * colors * sampleBytes)
                    copyColors(pending, into: &compact, colors: colors * sampleBytes,
                               sourceStride: inputChannels * sampleBytes, targetStride: colors * sampleBytes)
                    try queueStrip(compact, channels: channels)
                }
                rowsWritten += rows
                pending.removeAll(keepingCapacity: true)
            }

            try pixels { bytes, opaque in
                guard bytes.count.isMultiple(of: plan.rowBytes),
                      bytes.count / plan.rowBytes <= size.height - rowsWritten - pending.count / plan.rowBytes else {
                    throw IOError.writeFailed("invalid TIFF row count")
                }
                if !opaque, alpha == nil, !hasAlpha {
                    try promoteOpaquePrefix()
                    hasAlpha = true
                }
                var position = bytes.startIndex
                let stripBytes = plan.rows * plan.rowBytes
                while position < bytes.endIndex {
                    let end = min(bytes.endIndex, position + stripBytes - pending.count)
                    pending.append(bytes[position..<end])
                    position = end
                    if pending.count == stripBytes { try flush() }
                }
            }
            if !pending.isEmpty { try flush() }
            guard rowsWritten == size.height else { throw IOError.writeFailed("missing TIFF rows") }
            try writeBatch(channels: hasAlpha ? inputChannels : colors)
            if !(try output.offset()).isMultiple(of: 2) { try output.write(contentsOf: Data([0])) }
            guard let directory = UInt32(exactly: try output.offset()) else { throw tooLarge }
            try writeDirectory(size: size, channels: colors + (hasAlpha ? 1 : 0), depth: depth,
                               photometric: photometric, profile: profile, xmpPacket: xmpPacket, resolution: resolution,
                               compression: compression, predictor: predictor, alpha: hasAlpha,
                               strips: strips, rows: plan.rows, at: directory, to: output)
            try output.seek(toOffset: 4)
            var offset = Data()
            offset.appendBE(directory)
            try output.write(contentsOf: offset)
        })
    }

    private static var tooLarge: IOError { .writeFailed("the TIFF could exceed the classic 4 GiB file limit") }

    static func checkSize(_ size: IntSize) throws {
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else {
            throw IOError.writeFailed("invalid TIFF dimensions")
        }
    }

    private static func plan(size: IntSize, channels: Int, depth: Int, profileSize: Int,
                             compression: TIFFCompression) throws -> (rowBytes: Int, rows: Int) {
        try checkSize(size)
        let rowBytes = (size.width * channels * depth + 7) / 8
        let rows = max(1, min(64, (1 << 20) / rowBytes))
        let strips = (size.height + rows - 1) / rows
        let last = size.height - (strips - 1) * rows
        let pixelBound = (strips - 1) * compression.maximumEncodedBytes(rows * rowBytes)
            + compression.maximumEncodedBytes(last * rowBytes)
        // Header, aligned directory and values, including both strip arrays.
        guard profileSize <= Int(UInt32.max), pixelBound + profileSize + strips * 8 + 512 <= Int(UInt32.max) else {
            throw tooLarge
        }
        return (rowBytes, rows)
    }

    private static func copyColors(_ source: Data, into target: inout Data, colors: Int,
                                   sourceStride: Int, targetStride: Int) {
        source.withUnsafeBytes { src in
            target.withUnsafeMutableBytes { dst in
                guard let input = src.baseAddress, let output = dst.baseAddress else { return }
                for i in 0..<(src.count / sourceStride) {
                    (output + i * targetStride).copyMemory(from: input + i * sourceStride, byteCount: colors)
                }
            }
        }
    }

    private struct Field {
        let tag: UInt16
        let type: UInt16
        let count: UInt32
        let value: Data
    }

    private static func writeDirectory(size: IntSize, channels: Int, depth: Int, photometric: UInt16, profile: Data?,
                                       xmpPacket: Data?, resolution: Double, compression: TIFFCompression, predictor: Bool, alpha: Bool,
                                       strips: [(offset: UInt32, length: UInt32)], rows: Int, at directoryOffset: UInt32,
                                       to output: FileHandle) throws {
        var fields: [Field] = []
        func add<T: FixedWidthInteger>(_ tag: UInt16, _ type: UInt16, _ values: [T], count: UInt32? = nil) {
            var bytes = Data()
            for value in values { bytes.appendBE(value) }
            fields.append(Field(tag: tag, type: type, count: count ?? UInt32(values.count), value: bytes))
        }
        add(256, 4, [UInt32(size.width)])
        add(257, 4, [UInt32(size.height)])
        add(258, 3, [UInt16](repeating: UInt16(depth), count: channels))
        add(259, 3, [compression.tag])
        add(262, 3, [photometric])
        add(273, 4, strips.map(\.offset))
        add(274, 3, [UInt16(1)])
        add(277, 3, [UInt16(channels)])
        add(278, 4, [UInt32(rows)])
        add(279, 4, strips.map(\.length))
        let dpi = resolution.isFinite && resolution > 0 ? resolution : 72
        let numerator = UInt32((clamp(dpi, 0.001, Double(UInt32.max) / 1000) * 1000).rounded())
        add(282, 5, [numerator, 1000], count: 1)
        add(283, 5, [numerator, 1000], count: 1)
        add(284, 3, [UInt16(1)])
        add(296, 3, [UInt16(2)])
        if predictor { add(317, 3, [UInt16(2)]) }
        if photometric == 5 {
            add(332, 3, [UInt16(1)]) // Process CMYK
            add(334, 3, [UInt16(4)])
        }
        if alpha { add(338, 3, [UInt16(2)]) }
        add(339, 3, [UInt16](repeating: depth == 32 ? 3 : 1, count: channels))
        if let xmpPacket {
            fields.append(Field(tag: 700, type: 1, count: UInt32(xmpPacket.count), value: xmpPacket))
        }
        if let profile {
            fields.append(Field(tag: 34675, type: 7, count: UInt32(profile.count), value: profile))
        }

        var directory = Data()
        var payload = Data()
        let start = Int(directoryOffset) + 2 + fields.count * 12 + 4
        directory.appendBE(UInt16(fields.count))
        for field in fields {
            directory.appendBE(field.tag)
            directory.appendBE(field.type)
            directory.appendBE(field.count)
            if field.value.count <= 4 {
                directory.append(field.value)
                directory.append(contentsOf: repeatElement(0, count: 4 - field.value.count))
            } else {
                guard let offset = UInt32(exactly: start + payload.count) else { throw tooLarge }
                directory.appendBE(offset)
                payload.append(field.value)
                if !payload.count.isMultiple(of: 2) { payload.append(0) }
            }
        }
        guard start + payload.count <= Int(UInt32.max) else { throw tooLarge }
        directory.appendBE(UInt32(0))
        try output.write(contentsOf: directory)
        try output.write(contentsOf: payload)
    }
}
