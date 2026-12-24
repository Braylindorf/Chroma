import ChromaCore
import Compression
import Foundation

enum NativeChunks {
    private static let entrySize = 24
    private static let bandSize = 512 * 1024
    // Limit live payload buffers even on high-core-count Macs. Workers additionally have
    // one predictor buffer and the framework's codec scratch while encoding a chunk.
    private static let batchSize = 48
    typealias Codec = NativeTileCodec.Codec

    private struct Entry: Sendable {
        let offset: Int
        let stored: Int
        let expanded: Int
        let format: PixelFormat?
        let codec: Codec

        init(offset: Int, stored: Int, expanded: Int, format: PixelFormat?, codec: Codec) {
            self.offset = offset
            self.stored = stored
            self.expanded = expanded
            self.format = format
            self.codec = codec
        }

        init(_ directory: inout ByteReader, offset: Int, end: Int, version: Int) throws {
            let position = try directory.u64()
            let stored = try directory.u64()
            let expanded = try directory.u32()
            let flags = try directory.number(UInt32.self)
            guard position == offset, stored <= end - offset, expanded <= FileIO.maximumRasterBytes,
                  flags >> 16 == 0, let codec = Codec(rawValue: flags & 255),
                  version >= 2 || flags <= 1 else {
                throw IOError.corrupt("invalid Chroma chunk directory entry")
            }
            let format: PixelFormat?
            switch flags >> 8 {
            case 0: format = nil
            case 1: format = .rgba8
            case 2: format = .rgba16f
            case 3: format = .rgba32f
            case 4: format = .rgba16u
            default: throw IOError.corrupt("unknown Chroma tile format")
            }
            guard codec.isValid(for: format, version: version) else {
                throw IOError.corrupt("invalid Chroma codec for this tile format or version")
            }
            switch codec {
            case .raw:
                guard stored == expanded else { throw IOError.corrupt("invalid raw Chroma chunk size") }
            case .uniform:
                guard stored == (format?.bytesPerPixel ?? 1), expanded >= stored else {
                    throw IOError.corrupt("invalid uniform Chroma chunk size")
                }
            default:
                guard stored > 0, expanded > stored, !codec.isPredicted || format != nil else {
                    throw IOError.corrupt("invalid compressed Chroma chunk size")
                }
            }
            if codec == .uint16HalfGuide, stored <= UInt16HalfGuide.headerSize {
                throw IOError.corrupt("invalid Chroma UInt16 guide size")
            }
            if let format {
                guard expanded == Tile.size * Tile.size * format.bytesPerPixel else {
                    throw IOError.corrupt("invalid Chroma tile size")
                }
            }
            self.init(offset: offset, stored: stored, expanded: expanded, format: format, codec: codec)
        }

        func append(to directory: inout Data) {
            directory.appendBE(UInt64(offset))
            directory.appendBE(UInt64(stored))
            directory.appendBE(UInt32(expanded))
            let tag: UInt32 = switch format {
            case nil: 0; case .rgba8: 1; case .rgba16f: 2; case .rgba32f: 3; case .rgba16u: 4
            }
            directory.appendBE(tag << 8 | codec.rawValue)
        }

        func bytes(from data: Data) throws -> Data {
            let payload = data[offset..<(offset + stored)]
            if let algorithm = codec.algorithm {
                let predictorHeader = format == .rgba16f && codec.isPredicted ? HalfTilePredictor.headerSize : 0
                return try FileIO.inflate(payload, length: expanded + predictorHeader, algorithm: algorithm)
            }
            if codec == .uniform {
                if stored == 1 { return Data(repeating: payload[offset], count: expanded) }
                var output = Data(count: expanded)
                payload.withUnsafeBytes { pixel in
                    output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                        if stored == 4 {
                            target.bindMemory(to: UInt32.self).initialize(repeating: pixel.loadUnaligned(as: UInt32.self))
                        } else if stored == 8 {
                            target.bindMemory(to: UInt64.self).initialize(repeating: pixel.loadUnaligned(as: UInt64.self))
                        } else {
                            target.bindMemory(to: SIMD2<UInt64>.self).initialize(repeating: pixel.loadUnaligned(as: SIMD2<UInt64>.self))
                        }
                    }
                }
                return output
            }
            return payload
        }

        func tile(from data: Data, format: PixelFormat) throws -> Tile {
            if codec == .uint16HalfGuide { return try UInt16HalfGuide.decode(data[offset..<(offset + stored)]) }
            var raw = try bytes(from: data)
            if codec == .uint16LZFSE { return UInt16TilePredictor.restore(raw) }
            if codec.isPredicted {
                return try NativeTileCodec.restore(&raw, format: format)
            }
            return raw.withUnsafeBytes { Tile(format: format, bytes: $0) }
        }
    }

    final class Writer {
        private enum Input: Sendable {
            case tile(Tile)
            case inkTile(CMYKTile)
            case gray(ArraySlice<UInt8>)
            case preview(Data)
            case patternPlane(Data)

            func encode() -> (Codec, PixelFormat?, Int, Data) {
                switch self {
                case .inkTile(let tile):
                    let bytes = tile.storage.withBytes { Data($0) }
                    if let packed = FileIO.compress(bytes, algorithm: COMPRESSION_LZ4) {
                        return (.lz4, nil, bytes.count, packed)
                    }
                    return (.raw, nil, bytes.count, bytes)
                case .tile(let tile):
                    let (codec, bytes) = NativeTileCodec.encode(tile)
                    return (codec, tile.format, tile.storage.byteCount, bytes)
                case .gray(let band):
                    if let first = band.first, band.count > 1, band.withUnsafeBytes({
                        let start = $0.baseAddress!
                        return memcmp(start, start + 1, $0.count - 1) == 0
                    }) {
                        return (.uniform, nil, band.count, Data([first]))
                    }
                    let bytes = Data(band)
                    if let packed = FileIO.compress(bytes, algorithm: COMPRESSION_LZ4) {
                        return (.lz4, nil, bytes.count, packed)
                    }
                    return (.raw, nil, bytes.count, bytes)
                case .patternPlane(let bytes):
                    if let packed = FileIO.compress(bytes, algorithm: COMPRESSION_LZ4) {
                        return (.lz4, nil, bytes.count, packed)
                    }
                    return (.raw, nil, bytes.count, bytes)
                case .preview(let bytes):
                    return (.raw, nil, bytes.count, bytes)
                }
            }
        }

        private var inputs: [Input] = []
        private var patternIndices: [PatternFillPixels: Int] = [:]
        private var patternBytes = 0
        private(set) var patterns: [NativePattern] = []

        func pattern(_ pixels: PatternFillPixels) throws -> Int {
            if let index = patternIndices[pixels] { return index }
            let pattern = pixels.pattern
            let bytesToStore = pattern.rgba8.count + (pattern.rgba16?.count ?? 0) + (pattern.rgba32f?.count ?? 0)
            guard bytesToStore <= FileIO.maximumRasterBytes - patternBytes else { throw IOError.writeFailed("pattern table is too large") }
            patternBytes += bytesToStore
            let index = patterns.count
            let bytes = try add(.patternPlane(pattern.rgba8))
            let words = try pattern.rgba16.map { try add(.patternPlane($0)) }
            let floats = try pattern.rgba32f.map { try add(.patternPlane($0)) }
            patterns.append(NativePattern(id: pattern.id, name: pattern.name, size: pattern.size,
                                          bytes: bytes, words: words, floats: floats))
            patternIndices[pixels] = index
            return index
        }
        private var shared: [ObjectIdentifier: Int] = [:]
        var count: Int { inputs.count }

        private func add(_ input: Input) throws -> Int {
            guard count < Int(UInt32.max) else { throw IOError.writeFailed("too many Chroma chunks") }
            let id = count
            inputs.append(input)
            return id
        }

        func inkTile(_ tile: CMYKTile) throws -> Int {
            let key = ObjectIdentifier(tile.storage)
            if let id = shared[key] { return id }
            let id = try add(.inkTile(tile))
            shared[key] = id
            return id
        }

        func tile(_ tile: Tile) throws -> Int {
            let key = ObjectIdentifier(tile.storage)
            if let id = shared[key] { return id }
            let id = try add(.tile(tile))
            shared[key] = id
            return id
        }

        func gray(_ bytes: [UInt8]) throws -> [Int] {
            guard bytes.count <= FileIO.maximumRasterBytes else { throw IOError.writeFailed("Chroma mask exceeds the supported size") }
            return try stride(from: 0, to: bytes.count, by: bandSize).map { start in
                try add(.gray(bytes[start..<min(start + bandSize, bytes.count)]))
            }
        }

        func preview(_ bytes: Data) throws -> Int { try add(.preview(bytes)) }

        func write(offset: Int, append: (Data) throws -> Void) throws -> (Int, Data) {
            let inputs = self.inputs
            var offset = offset
            var directory = Data(capacity: inputs.count * entrySize)
            for start in stride(from: 0, to: inputs.count, by: batchSize) {
                let outputs = ParallelIO.collect(count: min(batchSize, inputs.count - start)) {
                    inputs[start + $0].encode()
                }
                for (codec, format, expanded, bytes) in outputs {
                    Entry(offset: offset, stored: bytes.count, expanded: expanded, format: format, codec: codec)
                        .append(to: &directory)
                    try append(bytes)
                    offset += bytes.count
                }
            }
            return (offset, directory)
        }
    }

    final class Reader {
        private let entries: [Entry]
        private let data: Data
        private let legacy: Bool
        let version: Int
        let promotesAdditiveSixteen: Bool
        private(set) var hasStoredWordRasters = false
        var hasStoredWordMasks = false
        private var consumed: Set<Int>
        private var tiles: [Int: Tile] = [:]
        private var inkTiles: [Int: CMYKTile] = [:]
        private var patterns: [PatternFillPixels] = []

        func loadPatterns(_ records: [NativePattern]) throws {
            guard records.count <= entries.count else { throw IOError.corrupt("too many pattern records") }
            // Bound the entire decoded table before inflating any plane.
            var total = 0
            for record in records {
                guard PatternFillPixels.validSize(record.size), record.words == nil || record.floats == nil else {
                    throw IOError.corrupt("invalid pattern dimensions or planes")
                }
                let pixels = record.size.width * record.size.height
                total += pixels * (4 + (record.words != nil ? 8 : record.floats != nil ? 16 : 0))
                guard total <= FileIO.maximumRasterBytes else { throw IOError.corrupt("pattern table is too large") }
            }
            patterns = try records.map { record in
                let count = record.size.width * record.size.height
                let bytes = try patternPlane(record.bytes, size: count * 4)
                let words = try record.words.map { try patternPlane($0, size: count * 8) }
                let floats = try record.floats.map { try patternPlane($0, size: count * 16) }
                let tile = PatternFillPixels(Pattern(id: record.id, name: record.name, size: record.size,
                                                     bytes: bytes, words: words, floats: floats))
                guard tile.isValid else { throw IOError.corrupt("invalid pattern samples") }
                return tile
            }
        }

        private func patternPlane(_ id: Int, size: Int) throws -> Data {
            guard entries.indices.contains(id), consumed.insert(id).inserted,
                  entries[id].format == nil, entries[id].expanded == size,
                  [.raw, .lz4].contains(entries[id].codec) else {
                throw IOError.corrupt("invalid pattern payload")
            }
            let entry = entries[id]
            // A raw slice must be rebased for Pattern's row-major indexing.
            if entry.codec == .raw { return Data(data[entry.offset..<(entry.offset + size)]) }
            return try entry.bytes(from: data)
        }

        func pattern(_ index: Int) throws -> PatternFillPixels {
            guard patterns.indices.contains(index) else { throw IOError.corrupt("missing pattern payload") }
            return patterns[index]
        }

        init(directory: inout ByteReader, count: Int, preview: Int, payloads: Range<Int>, version: Int,
             promotesAdditiveSixteen: Bool) throws {
            guard directory.remaining == count * entrySize else {
                throw IOError.corrupt("truncated Chroma chunk directory")
            }
            data = directory.data
            self.version = version
            self.promotesAdditiveSixteen = promotesAdditiveSixteen
            self.legacy = version < 2
            consumed = [preview]
            var entries: [Entry] = []
            entries.reserveCapacity(count)
            var offset = payloads.lowerBound
            for _ in 0..<count {
                let entry = try Entry(&directory, offset: offset, end: payloads.upperBound, version: version)
                entries.append(entry)
                offset += entry.stored
            }
            guard offset == payloads.upperBound,
                  legacy || entries[preview].format == nil && entries[preview].codec == .raw else {
                throw IOError.corrupt("invalid Chroma chunk layout")
            }
            self.entries = entries
        }

        func finish() throws {
            if version >= 7, consumed.count != entries.count {
                throw IOError.corrupt("unreferenced Chroma chunk")
            }
        }

        func loadTiles(_ ids: [Int], format: PixelFormat) throws {
            guard version >= 7 || format != .rgba16u else { throw IOError.corrupt("exact 16-bit raster requires Chroma 1.7") }
            if format == .rgba16u { hasStoredWordRasters = true }
            var pending: [(id: Int, entry: Entry)] = []
            for id in ids {
                guard entries.indices.contains(id) else { throw IOError.corrupt("missing Chroma tile chunk") }
                let entry = entries[id]
                if legacy {
                    guard format == .rgba16f, entry.expanded == Tile.componentCount * 2 else {
                        throw IOError.corrupt("unexpected legacy Chroma tile size")
                    }
                } else {
                    guard entry.format == format else { throw IOError.corrupt("inconsistent Chroma tile format") }
                }
                if consumed.insert(id).inserted {
                    pending.append((id, entry))
                } else if legacy {
                    throw IOError.corrupt("repeated legacy Chroma chunk")
                }
            }
            let jobs = pending
            let bytes = data
            let target = promotesAdditiveSixteen ? .rgba16u : format
            for start in stride(from: 0, to: jobs.count, by: batchSize) {
                let results = try ParallelIO.tryCollect(count: min(batchSize, jobs.count - start)) {
                    try jobs[start + $0].entry.tile(from: bytes, format: format).converted(to: target)
                }
                for (index, tile) in results.enumerated() {
                    tiles[jobs[start + index].id] = tile
                }
            }
        }

        func inkTile(_ id: Int, format: CMYKFormat) throws -> CMYKTile {
            if let tile = inkTiles[id], tile.format == format { return tile }
            guard entries.indices.contains(id), consumed.insert(id).inserted,
                  entries[id].format == nil, entries[id].expanded == format.byteCount,
                  [.raw, .lz4].contains(entries[id].codec) else { throw IOError.corrupt("invalid CMYK plane lengths or codec") }
            let data = try entries[id].bytes(from: self.data)
            var tile = CMYKTile(format: format)
            tile.editPlanes { ink, alpha in
                data.withUnsafeBytes { bytes in
                    ink.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[..<format.alphaOffset]))
                    alpha.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[format.alphaOffset...]))
                }
            }
            inkTiles[id] = tile
            return tile
        }

        func tile(_ id: Int) throws -> Tile {
            guard let tile = tiles[id] else { throw IOError.corrupt("missing Chroma tile") }
            return tile
        }

        func gray(legacy chunk: Int?, bands: [Int]?, count: Int) throws -> [UInt8] {
            if legacy, let chunk, bands == nil {
                return Array(try grayChunk(chunk, count: count))
            }
            guard !legacy, chunk == nil, let bands, bands.count == (count + bandSize - 1) / bandSize else {
                throw IOError.corrupt("invalid Chroma mask bands")
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(count)
            for id in bands {
                bytes.append(contentsOf: try grayChunk(id, count: min(count - bytes.count, bandSize)))
            }
            return bytes
        }

        /// Decode each band directly into the word plane. Legacy byte samples widen by 257.
        func grayWords(legacy chunk: Int?, bands: [Int]?, count: Int, sourceStride: Int) throws -> [UInt16] {
            let byteCount = count * sourceStride
            let ids: [Int]
            if legacy, let chunk, bands == nil {
                ids = [chunk]
            } else {
                guard !legacy, chunk == nil, let bands, bands.count == (byteCount + bandSize - 1) / bandSize else {
                    throw IOError.corrupt("invalid Chroma mask bands")
                }
                ids = bands
            }
            return try [UInt16](unsafeUninitializedCapacity: count) { output, initialized in
                var start = 0
                for id in ids {
                    let bytes = try grayChunk(id, count: legacy ? byteCount : min(byteCount - start, bandSize))
                    let offset = start / sourceStride
                    bytes.withUnsafeBytes { raw in
                        if sourceStride == 1 {
                            let source = raw.bindMemory(to: UInt8.self)
                            for i in source.indices { output[offset + i] = UInt16(source[i]) * 257 }
                        } else if let target = output.baseAddress {
                            // Native words are little-endian, as is the host on Apple silicon.
                            UnsafeMutableRawBufferPointer(start: target + offset, count: raw.count).copyMemory(from: raw)
                        }
                    }
                    start += bytes.count
                }
                initialized = count
            }
        }

        /// Account for a selection of another canvas without trusting its dimensions or expanding its bands.
        func discardSelection(legacy chunk: Int?, bands: [Int]?) throws {
            guard version >= 7 else { return }
            guard chunk == nil, let bands, bands.count <= FileIO.maximumRasterBytes / bandSize else {
                throw IOError.corrupt("invalid Chroma selection bands")
            }
            for (index, id) in bands.enumerated() {
                let entry = try takeGrayEntry(id)
                guard entry.expanded == bandSize || (index == bands.count - 1 && (1..<bandSize).contains(entry.expanded)) else {
                    throw IOError.corrupt("invalid Chroma selection band size")
                }
            }
        }

        private func takeGrayEntry(_ id: Int) throws -> Entry {
            guard entries.indices.contains(id), consumed.insert(id).inserted,
                  entries[id].format == nil else {
                throw IOError.corrupt("invalid Chroma mask chunk")
            }
            return entries[id]
        }

        private func grayChunk(_ id: Int, count: Int) throws -> Data {
            let entry = try takeGrayEntry(id)
            guard entry.expanded == count else { throw IOError.corrupt("invalid Chroma mask chunk size") }
            return try entry.bytes(from: data)
        }
    }
}

struct NativePattern: Codable {
    let id: UUID
    let name: String
    let size: IntSize
    let bytes: Int
    let words: Int?
    let floats: Int?
}
