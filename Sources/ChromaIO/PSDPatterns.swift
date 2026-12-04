import ChromaCore
import Foundation
import simd

/// Pattern resources and the layer descriptors that refer to them.
enum PSDPatterns {
    static let tags: Set<String> = ["Patt", "Pat2", "Pat3"]

    struct Reader {
        private var patterns: [String: PatternFillPixels] = [:]
        private var decodedBytes = 0

        mutating func read(_ source: inout ByteReader) {
            while source.remaining >= 4 {
                guard let count = try? source.u32(), count > 0, var body = try? source.section(count) else { return }
                if let (id, tile) = try? Self.pattern(&body, remaining: FileIO.maximumRasterBytes - decodedBytes),
                   patterns[id] == nil {
                    patterns[id] = tile
                    decodedBytes += tile.pattern.rgba8.count
                }
                if source.remaining > 0, (try? source.skip((4 - count % 4) % 4)) == nil { return }
            }
        }

        private static func pattern(_ source: inout ByteReader, remaining: Int) throws -> (String, PatternFillPixels)? {
            guard try source.u32() == 1 else { return nil }
            let mode = try source.u32()
            guard mode == 1 || mode == 3 else { return nil }
            try source.skip(4) // Reference point
            let name = try source.unicode()
            let length = Int(try source.u8())
            let id = String(decoding: try source.bytes(length), as: UTF8.self)
            guard !id.isEmpty, try source.u32() == 3 else { return nil }
            var list = try source.section(source.u32())
            let bounds = try PSDStructure.rect(&list)
            guard PatternFillPixels.validSize(bounds.size) else { return nil }
            let pixels = bounds.width * bounds.height
            guard pixels * 4 <= remaining else { return nil }
            let channels = try list.u32()
            let colors = mode == 1 ? 1 : 3
            guard (colors...56).contains(channels) else { return nil }
            var planes: [Data?] = []
            for channel in 0..<(channels + 2) {
                guard try list.u32() != 0 else { planes.append(nil); continue }
                var plane = try list.section(list.u32())
                guard plane.remaining > 0, channel < colors || channel == channels + 1 else {
                    planes.append(nil)
                    continue
                }
                guard try plane.u32() == 8, try PSDStructure.rect(&plane) == bounds,
                      try plane.u16() == 8 else { return nil }
                let method = try plane.u8()
                let bytes = try plane.bytes(plane.remaining)
                switch method {
                case 0 where bytes.count == pixels: planes.append(Data(bytes))
                case 1:
                    if let zipped = try? PSDZIP.Reader(bytes, length: pixels).read(offset: 0, count: pixels) {
                        planes.append(zipped)
                    } else {
                        var rows = ByteReader(Data(bytes))
                        let packed = try PSDChannels.PackedRows(&rows, rowBytes: bounds.width, rows: bounds.height, large: false)
                        guard rows.remaining == 0 else { return nil }
                        planes.append(try packed.decode(0..<bounds.height, parallel: false))
                    }
                case 2, 3:
                    var data = try PSDZIP.Reader(bytes, length: pixels).read(offset: 0, count: pixels)
                    if method == 3 { PSDZIP.undoPrediction(&data, rowBytes: bounds.width, depth: 8) }
                    planes.append(data)
                default: return nil
                }
            }
            guard let red = planes[0], let green = planes[mode == 1 ? 0 : 1],
                  let blue = planes[mode == 1 ? 0 : 2] else { return nil }
            let alpha = planes[channels + 1]
            var bytes = Data(count: pixels * 4)
            bytes.withUnsafeMutableBytes { raw in
                let output = raw.bindMemory(to: SIMD4<UInt8>.self)
                for i in 0..<pixels { output[i] = SIMD4(red[i], green[i], blue[i], alpha?[i] ?? 255) }
            }
            let tile = Pattern(id: UUID(uuidString: id) ?? UUID(), name: name.last == "\0" ? String(name.dropLast()) : name,
                               width: bounds.width, height: bounds.height, rgba8: bytes)
            return (id, PatternFillPixels(tile))
        }

        func fill(_ source: inout ByteReader, gray: GrayWorkingSpace?) throws -> PatternFill? {
            let descriptor = try PSDDescriptor.readVersioned(&source)
            guard let id = descriptor.object("Ptrn")?.text("Idnt"), let tile = patterns[id] else { return nil }
            let phase = descriptor.object("phase")
            let offset = SIMD2(phase?.scalar("Hrzn") ?? 0, phase?.scalar("Vrtc") ?? 0)
            let placement = PatternFill.Placement(scale: (descriptor.scalar("Scl ") ?? 100) / 100,
                                                  angle: descriptor.scalar("Angl") ?? 0, offset: offset,
                                                  linkWithLayer: descriptor.boolean("Algn") ?? true)
            guard placement.isValid else { return nil }
            let fill = PatternFill(storage: tile, placement: placement)
            guard let gray else { return fill }
            // A grayscale resource already carries neutral codes. Convert chromatic resources entering Gray.
            return fill.mappingColors(to: .rgba8) { color in
                color.r == color.g && color.g == color.b ? color : gray.chromeColor(color)
            }
        }
    }

    struct Writer {
        private var ids: [PatternFillPixels: String] = [:]
        private var usedIDs: Set<String> = []
        private var entries = Data()

        mutating func descriptor(_ fill: PatternFill, layout: PSDColorLayout) throws -> Data? {
            guard fill.isValid else { throw IOError.writeFailed("invalid pattern fill") }
            let tile = fill.pattern
            guard !fill.hasFiniteDomain, (layout.mode == .rgb || layout.mode == .grayscale), tile.rgba16 == nil, tile.rgba32f == nil else { return nil }
            // A scaled rotation can be expressed in PtFl. A reflection or a nonuniform affine uses the cached channels.
            let forward = fill.inverse.inverse
            let x = forward.columns.0, y = forward.columns.1
            let scale = simd_length(x)
            guard (0.01...10).contains(scale), simd_length(y - SIMD2(-x.y, x.x)) < 1e-8 else { return nil }
            let id: String
            if let existing = ids[fill.storage] {
                id = existing
            } else {
                let requested = tile.id.uuidString
                id = usedIDs.contains(requested) ? UUID().uuidString : requested
                usedIDs.insert(id)
                ids[fill.storage] = id
                try Self.append(tile, id: id, gray: layout.mode == .grayscale, to: &entries)
            }
            let pattern = PSDDescriptor(type: "Ptrn", entries: [("Nm  ", .text(tile.name)), ("Idnt", .text(id))])
            let phase = PSDDescriptor(type: "Pnt ", entries: [
                ("Hrzn", .double(fill.offset.x)), ("Vrtc", .double(fill.offset.y))
            ])
            return PSDDescriptor(type: "null", entries: [
                ("Ptrn", .object(pattern)), ("Scl ", .unit("#Prc", scale * 100)),
                ("Angl", .unit("#Ang", atan2(-x.y, x.x) * 180 / .pi)),
                ("Algn", .boolean(fill.linkWithLayer)), ("phase", .object(phase))
            ]).versionedBytes()
        }

        func block() throws -> Data {
            guard !entries.isEmpty else { return Data() }
            var result = Data()
            try PSDStructure.appendTaggedBlock("Patt", entries, to: &result, alignment: 4)
            return result
        }

        private static func append(_ tile: Pattern, id: String, gray: Bool, to output: inout Data) throws {
            var entry = Data()
            entry.appendBE(UInt32(1))
            entry.appendBE(UInt32(gray ? 1 : 3))
            entry.appendBE(UInt16(0))
            entry.appendBE(UInt16(0))
            entry.appendUnicode(tile.name + "\0")
            entry.append(UInt8(id.utf8.count))
            entry.append(contentsOf: id.utf8)
            entry.appendBE(UInt32(3))
            var list = Data()
            let rect = IntRect(size: tile.size)
            try PSDStructure.appendRect(rect, to: &list)
            list.appendBE(UInt32(gray ? 1 : 3))
            for channel in (gray ? [0, -1, 3] : [0, 1, 2, -1, 3]) {
                list.appendBE(UInt32(channel < 0 ? 0 : 1))
                guard channel >= 0 else { continue }
                let count = tile.width * tile.height
                list.appendBE(UInt32(23 + count))
                list.appendBE(UInt32(8))
                try PSDStructure.appendRect(rect, to: &list)
                list.appendBE(UInt16(8))
                list.append(0) // Raw samples
                var plane = Data(count: count)
                tile.rgba8.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    plane.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                        for i in 0..<count { destination[i] = bytes[4 * i + channel] }
                    }
                }
                list.append(plane)
            }
            try entry.appendSized(list)
            try output.appendSized(entry)
            output.append(contentsOf: repeatElement(0, count: (4 - entry.count % 4) % 4))
        }
    }
}
