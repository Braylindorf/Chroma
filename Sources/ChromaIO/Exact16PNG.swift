import ChromaCore
import Foundation
import Dispatch
import zlib

enum Exact16PNG {
    static let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])

    static func read(_ data: Data) throws -> Document? {
        guard data.starts(with: signature), data.count >= 33, data[24] == 16 else { return nil }
        guard RasterICC.tag(data, 12, "IHDR"), RasterICC.number(data, 8, 4) == 13 else {
            throw IOError.corrupt("invalid 16-bit PNG header")
        }
        let gray: Bool, alpha: Bool
        switch data[25] {
        case 0: (gray, alpha) = (true, false)
        case 2: (gray, alpha) = (false, false)
        case 4: (gray, alpha) = (true, true)
        case 6: (gray, alpha) = (false, true)
        default: return nil
        }
        guard data[26] == 0, data[27] == 0, data[28] == 0 else { return nil }
        let size = IntSize(width: RasterICC.number(data, 16, 4), height: RasterICC.number(data, 20, 4))
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else { throw IOError.corrupt("invalid PNG dimensions") }
        let colorTag = try RasterColorTag.read(data, container: .png)
        if case .hdr = colorTag { return nil }
        var pieces: [Range<Int>] = []
        var offset = 8
        var ended = false, separated = false
        var resolution = 72.0
        var supported = true
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let source = bytes.bindMemory(to: UInt8.self)
            while offset <= data.count - 12 {
                let count = RasterICC.number(data, offset, 4)
                guard count <= Int(Int32.max), count <= data.count - offset - 12 else { throw IOError.corrupt("truncated PNG chunk") }
                let tag = offset + 4
                let body = (offset + 8)..<(offset + 8 + count)
                let expectedCRC = RasterICC.number(data, body.upperBound, 4)
                guard crc32(0, source.baseAddress?.advanced(by: tag), UInt32(count + 4)) == expectedCRC else {
                    throw IOError.corrupt("bad PNG chunk checksum")
                }
                offset = body.upperBound + 4
                let kind = String(decoding: data[tag..<(tag + 4)], as: UTF8.self)
                if kind == "IDAT" {
                    guard !separated, pieces.count < 1_000_000 else { throw IOError.corrupt("invalid PNG IDAT sequence") }
                    if !body.isEmpty { pieces.append(body) }
                    continue
                }
                if !pieces.isEmpty { separated = true }
                switch kind {
                case "IHDR":
                    guard tag == 12 else { throw IOError.corrupt("duplicate PNG header") }
                case "IEND":
                    guard body.isEmpty, offset == data.count else { throw IOError.corrupt("invalid PNG end chunk") }
                    ended = true
                case "pHYs":
                    if count == 9, data[body.upperBound - 1] == 1 {
                        let ppm = RasterICC.number(data, body.lowerBound, 4)
                        if ppm > 0 { resolution = Double(ppm) * 0.0254 }
                    }
                case "cICP", "iCCP", "sRGB", "gAMA", "cHRM":
                    guard pieces.isEmpty else { throw IOError.corrupt("PNG color chunk follows image data") }
                case "PLTE": break // Suggested palette for RGB, not used to interpret the samples.
                case "tRNS", "eXIf", "acTL", "sBIT": supported = false; return
                default:
                    if source[tag] & 0x20 == 0 { supported = false; return } // Unrecognized critical chunk.
                }
                if ended { break }
            }
        }
        // Excluded layouts take the ordinary raster path. A truncated eligible file is an error.
        guard supported else { return nil }
        guard ended else { throw IOError.corrupt("PNG end chunk missing") }
        guard !pieces.isEmpty else { throw IOError.corrupt("PNG image data missing") }
        let profile = try colorTag?.bytes(gray: gray)
        let bpp = 2 * ((gray ? 1 : 3) + (alpha ? 1 : 0))
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let input = bytes.bindMemory(to: UInt8.self)
            guard let base = input.baseAddress else { throw IOError.corrupt("missing PNG data") }
            var stream = z_stream()
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw IOError.corrupt("could not initialize PNG decompression")
            }
            defer { inflateEnd(&stream) }
            var work = Data(count: size.width * bpp + 1)
            var previous = Data(count: work.count)
            var next = 0
            var status: Int32 = Z_OK
            func supplyInput() {
                if stream.avail_in == 0, next < pieces.count {
                    let piece = pieces[next]
                    stream.next_in = UnsafeMutablePointer(mutating: base + piece.lowerBound)
                    stream.avail_in = UInt32(piece.count)
                    next += 1
                }
            }
            func inflateBytes(into out: UnsafeMutableBufferPointer<UInt8>) throws -> Int {
                stream.next_out = out.baseAddress
                stream.avail_out = UInt32(out.count)
                while stream.avail_out > 0, status != Z_STREAM_END {
                    supplyInput()
                    let before = stream.avail_out
                    status = inflate(&stream, Z_NO_FLUSH)
                    guard status == Z_STREAM_END || (status == Z_OK && (before != stream.avail_out || stream.avail_in == 0)) else {
                        throw IOError.corrupt("invalid PNG compressed rows")
                    }
                }
                return out.count - Int(stream.avail_out)
            }
            let document = try Exact16Rows.document(size: size, gray: gray, alpha: alpha, profile: profile,
                                                        resolution: resolution, littleEndian: false) { _ in
                try work.withUnsafeMutableBytes { raw in
                    let current = raw.bindMemory(to: UInt8.self)
                    guard try inflateBytes(into: current) == current.count else { throw IOError.corrupt("short PNG row") }
                    try previous.withUnsafeBytes { raw in
                        try unfilter(current, previous: raw.bindMemory(to: UInt8.self), bpp: bpp)
                    }
                }
                swap(&work, &previous)
                return previous.dropFirst()
            }
            var extra: UInt8 = 0
            let count = try withUnsafeMutablePointer(to: &extra) {
                try inflateBytes(into: UnsafeMutableBufferPointer(start: $0, count: 1))
            }
            guard count == 0, status == Z_STREAM_END, stream.avail_in == 0, next == pieces.count else {
                throw IOError.corrupt("extra PNG compressed data")
            }
            return document
        }
    }

    private static func unfilter(_ row: UnsafeMutableBufferPointer<UInt8>, previous: UnsafeBufferPointer<UInt8>,
                                 bpp: Int) throws {
        switch row[0] {
        case 0: break
        case 1:
            for i in (1 + bpp)..<row.count { row[i] &+= row[i - bpp] }
        case 2:
            for i in 1..<row.count { row[i] &+= previous[i] }
        case 3:
            for i in 1..<row.count {
                let left = i > bpp ? Int(row[i - bpp]) : 0
                row[i] &+= UInt8((left + Int(previous[i])) / 2)
            }
        case 4:
            for i in 1..<row.count {
                let a = i > bpp ? Int(row[i - bpp]) : 0
                let b = Int(previous[i])
                let c = i > bpp ? Int(previous[i - bpp]) : 0
                let pa = abs(b - c), pb = abs(a - c), pc = abs(a + b - 2 * c)
                row[i] &+= UInt8(pa <= pb && pa <= pc ? a : pb <= pc ? b : c)
            }
        default: throw IOError.corrupt("unknown PNG row filter")
        }
    }

    static func write(_ raster: RasterContent, size: IntSize, gray: Bool, profile: Data?, resolution: Double,
                      clipboard: Bool = false, xmpPacket: Data? = nil, output: (Data) throws -> Void) throws {
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
        let alpha = try !Exact16Rows.isOpaque(raster, size: size)
        try writeHeader(size: size, gray: gray, alpha: alpha, profile: profile, resolution: resolution,
                        xmpPacket: xmpPacket, output: output)
        let rowBytes = size.width * ((gray ? 1 : 3) + (alpha ? 1 : 0)) * 2 + 1
        let rowsPerBand = max(1, (2 << 20) / rowBytes)
        if clipboard && size.height > rowsPerBand {
            try writeParallelData(raster, size: size, gray: gray, alpha: alpha, rowBytes: rowBytes,
                                  rowsPerBand: rowsPerBand, output: output)
        } else {
            _ = try compress(level: clipboard ? Z_BEST_SPEED : Z_DEFAULT_COMPRESSION, raw: false, rows: { consume in
                try Exact16Rows.encode(raster, size: size, gray: gray, littleEndian: false, alpha: alpha, leadingBytes: 1,
                                       consume: consume)
            }) { try output(chunk("IDAT", $0)) }
        }
        try output(chunk("IEND", Data()))
    }

    static func checkSize(_ size: IntSize) throws {
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else {
            throw IOError.writeFailed("invalid 16-bit PNG dimensions")
        }
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
    }

    /// Consume each composite band once. Scratch holds converted rows while opacity is resolved.
    static func write(_ source: any CompositeBandSource, layout: RasterExportLayout,
                      profile: Data?, resolution: Double, xmpPacket: Data? = nil, to url: URL) throws {
        let size = source.size
        try checkSize(size)
        let rowBytes = layout.rowBytes(size.width)
        let colors = layout.colorChannels
        try FileIO.withScratch { scratch in
            var opaque = true
            try layout.writePackedRows(source) { row, bandOpaque in
                opaque = opaque && bandOpaque
                try scratch.write(contentsOf: row)
            }
            try scratch.seek(toOffset: 0)
            try FileIO.atomically(to: url, format: .png) { output in
                func write(_ bytes: Data) throws { try output.write(contentsOf: bytes) }
                try writeHeader(size: size, gray: colors == 1, alpha: !opaque, profile: profile,
                                resolution: resolution, xmpPacket: xmpPacket, output: write)
                let stride = (colors + 1) * 2
                var scanline = Data(count: size.width * (opaque ? colors * 2 : stride) + 1)
                _ = try compress(level: Z_DEFAULT_COMPRESSION, raw: false, rows: { consume in
                    for _ in 0..<size.height {
                        try Task.checkCancellation()
                        let row = try FileIO.readExactly(rowBytes, from: scratch)
                        if opaque {
                            row.withUnsafeBytes { input in
                                scanline.withUnsafeMutableBytes { target in
                                    guard let src = input.baseAddress, let dst = target.baseAddress else { return }
                                    for x in 0..<size.width {
                                        (dst + 1 + x * colors * 2).copyMemory(from: src + x * stride, byteCount: colors * 2)
                                    }
                                }
                            }
                        } else {
                            scanline.replaceSubrange(1..<scanline.count, with: row)
                        }
                        try consume(scanline)
                    }
                }) { try write(chunk("IDAT", $0)) }
                try write(chunk("IEND", Data()))
            }
        }
    }

    private static func writeHeader(size: IntSize, gray: Bool, alpha: Bool, profile: Data?, resolution: Double,
                                    xmpPacket: Data?, output: (Data) throws -> Void) throws {
        var header = Data()
        header.appendBE(UInt32(size.width))
        header.appendBE(UInt32(size.height))
        let colorType: UInt8 = gray ? (alpha ? 4 : 0) : (alpha ? 6 : 2)
        header.append(contentsOf: [16, colorType, 0, 0, 0])
        var preamble = signature
        preamble.append(chunk("IHDR", header))
        if resolution.isFinite, resolution > 0, resolution / 0.0254 <= Double(UInt32.max) {
            let ppm = UInt32((resolution / 0.0254).rounded())
            var density = Data()
            density.appendBE(ppm)
            density.appendBE(ppm)
            density.append(1)
            preamble.append(chunk("pHYs", density))
        }
        try output(profile.map { try RasterICCExport.exact($0, in: preamble, container: .png) } ?? preamble)
        if let xmpPacket {
            // The registered XMP iTXt keyword, followed by uncompressed UTF-8 with no language tag.
            let keyword = Data("XML:com.adobe.xmp\0\0\0\0\0".utf8)
            try output(chunk("iTXt", keyword + xmpPacket))
        }
    }

    private struct CompressedBand {
        let bytes: Data
        let checksum: UInt
        let inputLength: Int
    }

    private static func writeParallelData(_ raster: RasterContent, size: IntSize, gray: Bool, alpha: Bool, rowBytes: Int,
                                          rowsPerBand: Int, output: (Data) throws -> Void) throws {
        // PNG carries one zlib stream. Raw DEFLATE bands end in a byte-aligned
        // nonfinal block, so workers can compress independently before ordered output.
        try output(chunk("IDAT", Data([0x78, 0x01])))
        let lanes = 4
        var checksum: UInt = 1
        for first in stride(from: 0, to: size.height, by: rowsPerBand * lanes) {
            try Task.checkCancellation()
            let count = min(lanes, (size.height - first + rowsPerBand - 1) / rowsPerBand)
            var bands = [Result<CompressedBand, Error>?](repeating: nil, count: count)
            bands.withUnsafeMutableBufferPointer { buffer in
                // The workers write disjoint result slots and return before the buffer is released.
                nonisolated(unsafe) let results = buffer
                DispatchQueue.concurrentPerform(iterations: count) { lane in
                    results[lane] = Result {
                        let y = first + lane * rowsPerBand
                        let rows = y..<min(y + rowsPerBand, size.height)
                        var bytes = Data()
                        let adler = try compress(level: Z_BEST_SPEED, raw: true, rows: { consume in
                            try Exact16Rows.encode(raster, size: size, gray: gray, littleEndian: false, alpha: alpha,
                                                   leadingBytes: 1, rows: rows, consume: consume)
                        }) { bytes.append($0) }
                        return CompressedBand(bytes: bytes, checksum: adler, inputLength: rows.count * rowBytes)
                    }
                }
            }
            for result in bands {
                guard let band = try result?.get() else { throw IOError.writeFailed("missing compressed PNG band") }
                try output(chunk("IDAT", band.bytes))
                checksum = adler32_combine(checksum, band.checksum, band.inputLength)
            }
        }
        // Empty final stored block followed by the Adler-32 of all uncompressed rows.
        var trailer = Data([1, 0, 0, 255, 255])
        trailer.appendBE(UInt32(checksum))
        try output(chunk("IDAT", trailer))
    }

    private static func compress(level: Int32, raw: Bool, rows: ((Data) throws -> Void) throws -> Void,
                                 output: (Data) throws -> Void) throws -> UInt {
        try withoutActuallyEscaping(output) { write in
            var stream = z_stream()
            let window = raw ? -MAX_WBITS : MAX_WBITS
            guard deflateInit2_(&stream, level, Z_DEFLATED, window, 8, Z_DEFAULT_STRATEGY,
                               ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw IOError.writeFailed("could not initialize PNG compression")
            }
            defer { deflateEnd(&stream) }
            var checksum: UInt = 1
            var compressed = Data(count: 64 * 1024)
            func pump(_ flush: Int32) throws {
                repeat {
                    let status = compressed.withUnsafeMutableBytes { raw in
                        stream.next_out = raw.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = UInt32(raw.count)
                        return deflate(&stream, flush)
                    }
                    guard status == Z_OK || status == Z_STREAM_END else { throw IOError.writeFailed("could not compress PNG rows") }
                    let count = compressed.count - Int(stream.avail_out)
                    if count > 0 { try write(compressed.prefix(count)) }
                    if status == Z_STREAM_END { break }
                } while stream.avail_in != 0 || stream.avail_out == 0 || flush == Z_FINISH
            }
            try rows { row in
                try row.withUnsafeBytes { raw in
                    stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
                    stream.avail_in = UInt32(raw.count)
                    if window < 0 { checksum = adler32(checksum, stream.next_in, stream.avail_in) }
                    try pump(Z_NO_FLUSH)
                }
            }
            try pump(raw ? Z_SYNC_FLUSH : Z_FINISH)
            return checksum
        }
    }

    static func chunk(_ tag: String, _ body: Data) -> Data {
        var bytes = Data()
        bytes.appendBE(UInt32(body.count))
        bytes.appendTag(tag)
        bytes.append(body)
        let crc = bytes.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: 4), UInt32(raw.count - 4))
        }
        bytes.appendBE(UInt32(crc))
        return bytes
    }
}
