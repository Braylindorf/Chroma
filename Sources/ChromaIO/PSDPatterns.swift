import ChromaCore
import Foundation
import simd

/// Pattern resources and the layer descriptors that refer to them.
enum PSDPatterns {
    static let tags: Set<String> = ["Patt", "Pat2", "Pat3"]

    struct Reader {
        private var patterns: [String: PatternFillPixels] = [:]
        private var decodedBytes = 0
        /// The writer can retain the colors, but not the original index table.
        private(set) var expandedPalette = false

        mutating func read(_ source: inout ByteReader) {
            while source.remaining >= 4 {
                guard let count = try? source.u32(), count > 0, var body = try? source.section(count) else { return }
                if let (id, tile, indexed) = try? Self.pattern(&body, remaining: FileIO.maximumRasterBytes - decodedBytes),
                   patterns[id] == nil {
                    patterns[id] = tile
                    if indexed { expandedPalette = true }
                    decodedBytes += tile.pattern.rgba8.count
                        + (tile.pattern.rgba16?.count ?? tile.pattern.rgba32f?.count ?? 0)
                }
                if source.remaining > 0, (try? source.skip((4 - count % 4) % 4)) == nil { return }
            }
        }

        private static func pattern(_ source: inout ByteReader, remaining: Int) throws -> (String, PatternFillPixels, Bool)? {
            guard try source.u32() == 1 else { return nil }
            let mode = try source.u32()
            guard (1...3).contains(mode) else { return nil }
            try source.skip(4) // Reference point
            let storedName = try source.unicode()
            let length = Int(try source.u8())
            let id = String(decoding: try source.bytes(length), as: UTF8.self)
            guard !id.isEmpty else { return nil }
            var palette = [SIMD4<UInt8>]()
            if mode == 2 {
                let table = Array(try source.bytes(256 * 3))
                let count = try source.u16(), transparent = try source.u16()
                guard (1...256).contains(count) else { return nil }
                palette = (0..<count).map { i in
                    SIMD4(table[3 * i], table[3 * i + 1], table[3 * i + 2], i == transparent ? 0 : 255)
                }
            }
            guard try source.u32() == 3 else { return nil }
            var list = try source.section(source.u32())
            let bounds = try PSDStructure.rect(&list)
            guard PatternFillPixels.validSize(bounds.size) else { return nil }
            let pixels = bounds.width * bounds.height
            guard pixels * 4 <= remaining else { return nil }
            let channels = try list.u32()
            let colors = mode == 3 ? 3 : 1
            guard (colors...56).contains(channels) else { return nil }
            var planes: [Data?] = []
            var depth: Int?
            for channel in 0..<(channels + 2) {
                guard try list.u32() != 0 else { planes.append(nil); continue }
                var plane = try list.section(list.u32())
                guard plane.remaining > 0, channel < colors || channel == channels + 1 else {
                    planes.append(nil)
                    continue
                }
                let planeDepth = try plane.u32()
                guard mode != 2 || planeDepth == 8, [8, 16, 32].contains(planeDepth), depth == nil || depth == planeDepth,
                      try PSDStructure.rect(&plane) == bounds, try plane.u16() == planeDepth else { return nil }
                depth = planeDepth
                let sampleBytes = planeDepth / 8
                guard pixels * (sampleBytes == 1 ? 4 : 4 + 4 * sampleBytes) <= remaining else { return nil }
                let length = pixels * sampleBytes
                let rowBytes = bounds.width * sampleBytes
                let method = try plane.u8()
                let bytes = try plane.bytes(plane.remaining)
                switch method {
                case 0 where bytes.count == length: planes.append(Data(bytes))
                case 1:
                    if let zipped = try? PSDZIP.Reader(bytes, length: length).read(offset: 0, count: length) {
                        planes.append(zipped)
                    } else {
                        var rows = ByteReader(Data(bytes))
                        let packed = try PSDChannels.PackedRows(&rows, rowBytes: rowBytes, rows: bounds.height, large: false)
                        guard rows.remaining == 0 else { return nil }
                        planes.append(try packed.decode(0..<bounds.height, parallel: false))
                    }
                case 2, 3:
                    var data = try PSDZIP.Reader(bytes, length: length).read(offset: 0, count: length)
                    if method == 3 { PSDZIP.undoPrediction(&data, rowBytes: rowBytes, depth: planeDepth) }
                    planes.append(data)
                default: return nil
                }
            }
            guard let red = planes[0], let green = planes[colors == 1 ? 0 : 1],
                  let blue = planes[colors == 1 ? 0 : 2] else { return nil }
            let alpha = planes[channels + 1]
            let name = storedName.last == "\0" ? String(storedName.dropLast()) : storedName
            var tile: Pattern
            switch depth {
            case 16:
                func word(_ bytes: Data, _ index: Int) -> UInt16 {
                    let i = bytes.startIndex + index * 2
                    return UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
                }
                tile = Pattern(name: name, size: bounds.size, words: (0..<pixels).map { i in
                    SIMD4(word(red, i), word(green, i), word(blue, i), alpha.map { word($0, i) } ?? .max)
                })
            case 32:
                func sample(_ data: Data, _ index: Int) -> Float {
                    data.withUnsafeBytes {
                        Float(bitPattern: UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
                    }
                }
                var colors: [SIMD4<Float>] = []
                colors.reserveCapacity(pixels)
                for i in 0..<pixels {
                    let a = alpha.map { sample($0, i) } ?? 1
                    let rgb = SIMD3(sample(red, i), sample(green, i), sample(blue, i)) * a
                    guard (0...1).contains(a), rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return nil }
                    colors.append(SIMD4(rgb, a))
                }
                tile = Pattern(name: name, size: bounds.size, floatPixels: colors)
            default:
                if mode == 2, palette.count < 256, red.contains(where: { Int($0) >= palette.count }) { return nil }
                var bytes = Data(count: pixels * 4)
                bytes.withUnsafeMutableBytes { raw in
                    let output = raw.bindMemory(to: SIMD4<UInt8>.self)
                    if mode == 2 {
                        for i in 0..<pixels {
                            var color = palette[Int(red[i])]
                            if color.w != 0 { color.w = alpha?[i] ?? 255 }
                            output[i] = color
                        }
                    } else {
                        for i in 0..<pixels { output[i] = SIMD4(red[i], green[i], blue[i], alpha?[i] ?? 255) }
                    }
                }
                tile = Pattern(name: name, width: bounds.width, height: bounds.height, rgba8: bytes)
            }
            tile.id = UUID(uuidString: id) ?? UUID()
            return (id, PatternFillPixels(tile), mode == 2)
        }

        func fill(_ source: inout ByteReader, gray: GrayWorkingSpace?) throws -> PatternFill? {
            try fill(PSDDescriptor.readVersioned(&source), gray: gray)
        }

        func fill(_ descriptor: PSDDescriptor, nativeWriter: Bool = false, keepsEarlierLook: Bool = false,
                  gray: GrayWorkingSpace?) -> PatternFill? {
            guard let id = descriptor.object("Ptrn")?.text("Idnt"), let tile = patterns[id] else { return nil }
            let phase = descriptor.object("phase")
            let offset = SIMD2(phase?.scalar("Hrzn") ?? 0, phase?.scalar("Vrtc") ?? 0)
            let geometry = descriptor.object("chromaPatternGeometry")
            var placement = PatternFill.Placement(scale: geometry?.scalar("scale") ?? (descriptor.scalar("Scl ") ?? 100) / 100,
                                                  angle: geometry?.scalar("angle") ?? descriptor.scalar("Angl") ?? 0, offset: offset,
                                                  linkWithLayer: descriptor.boolean("Algn") ?? true)
            if let geometry {
                guard let xx = geometry.scalar("xx"), let xy = geometry.scalar("xy"),
                      let yx = geometry.scalar("yx"), let yy = geometry.scalar("yy") else { return nil }
                placement.basis = SIMD4(xx, xy, yx, yy)
            }
            placement.usesPixelGrid = PSDEffects.Drawing.current(descriptor, nativeWriter: nativeWriter, keepsEarlierLook: keepsEarlierLook)
            guard placement.isValid else { return nil }
            let fill = PatternFill(storage: tile, placement: placement)
            guard let gray else { return fill }
            // A grayscale resource already carries neutral codes. Convert chromatic resources entering Gray.
            return fill.mappingColors(to: tile.pattern.fillFormat) { color in
                color.r == color.g && color.g == color.b ? color : gray.chromeColor(color)
            }
        }
    }

    struct Writer {
        private var ids: [PatternFillPixels: String] = [:]
        private var usedIDs: Set<String> = []
        private var entries = Data()

        mutating func descriptor(_ fill: PatternFill, layout: PSDColorLayout, reference: SIMD2<Double>? = nil) throws -> Data? {
            try fields(fill, layout: layout, overlay: false, reference: reference)
                .map { PSDDescriptor(type: "null", entries: $0).versionedBytes() }
        }

        mutating func overlay(_ effect: PatternOverlayEffect, layout: PSDColorLayout,
                              reference: SIMD2<Double>? = nil) throws -> [PSDEffects.Entry]? {
            guard effect.isValid else { throw IOError.writeFailed("invalid Pattern Overlay") }
            return try fields(effect.fill, layout: layout, overlay: true, reference: reference)
        }

        /// Whether a Pattern Fill layer gets a descriptor. The writer stores the others as pixels.
        static func keepsEditable(_ fill: PatternFill, mode: ColorMode) -> Bool {
            let forward = fill.inverse.inverse
            let x = forward.columns.0, y = forward.columns.1
            return !fill.hasFiniteDomain && (mode == .rgb || mode == .grayscale)
                // With room for rounding, because the descriptor clamps the scale.
                && (0.0099999...10.00001).contains(simd_length(x)) && simd_length(y - SIMD2(-x.y, x.x)) < 1e-8
                && fill.pattern.rgba16 == nil && fill.pattern.rgba32f == nil
        }

        private mutating func fields(_ fill: PatternFill, layout: PSDColorLayout, overlay: Bool,
                                     reference: SIMD2<Double>?) throws -> [PSDEffects.Entry]? {
            guard fill.isValid else { throw IOError.writeFailed("invalid pattern fill") }
            let tile = fill.pattern
            guard overlay ? !fill.hasFiniteDomain && [.rgb, .grayscale, .lab].contains(layout.mode)
                    : Self.keepsEditable(fill, mode: layout.mode) else { return nil }
            // What the standard fields can hold, as a reader gets it back.
            var flat = fill
            if fill.placement.basis != SIMD4(1, 0, 0, 1) {
                let x = fill.inverse.inverse.columns.0
                flat.placement.basis = SIMD4(1, 0, 0, 1)
                flat.scale = simd_length(x)
                flat.angle = atan2(-x.y, x.x) * 180 / .pi
            } else if abs(flat.angle) > 180 {
                flat.angle.formRemainder(dividingBy: 360)
            }
            let percent = clamp(flat.scale, 0.01, 10) * 100
            flat.scale = percent / 100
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
            // The reader adds the pivot once for a linked phase. The sampler stays in document coordinates.
            var placement = fill
            if fill.linkWithLayer, let reference { placement.offset -= reference }
            guard placement.isValid else { throw IOError.writeFailed("invalid PSD pattern phase") }
            let phase = PSDDescriptor(type: "Pnt ", entries: [
                ("Hrzn", .double(placement.offset.x)), ("Vrtc", .double(placement.offset.y))
            ])
            var fields: [PSDEffects.Entry] = [
                ("Ptrn", .object(pattern)), ("Scl ", .unit("#Prc", percent)),
                ("Angl", .unit("#Ang", flat.angle)),
                ("Algn", .boolean(fill.linkWithLayer)), ("phase", .object(phase))
            ]
            let basis = fill.placement.basis
            // The exact placement, with the angle and the canvas edits apart, when the standard fields would draw another one.
            let edited = basis != SIMD4(1, 0, 0, 1) || !(-180...360).contains(fill.angle)
            if !fill.sharesGrid(with: flat) || edited && (overlay || fill.drawsOnPixelGrid) {
                let geometry = PSDDescriptor(type: "null", entries: [
                    ("scale", .double(fill.scale)), ("angle", .double(fill.angle)),
                    ("xx", .double(basis.x)), ("xy", .double(basis.y)),
                    ("yx", .double(basis.z)), ("yy", .double(basis.w))
                ])
                fields.append(("chromaPatternGeometry", .object(geometry)))
            }
            fields += PSDEffects.Drawing.fields(fill.placement.usesPixelGrid)
            return fields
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
            let input = tile.rgba32f ?? tile.rgba16 ?? tile.rgba8
            let depth = tile.fillFormat.bitDepth.rawValue
            let sampleBytes = depth / 8
            for channel in (gray ? [0, -1, 3] : [0, 1, 2, -1, 3]) {
                list.appendBE(UInt32(channel < 0 ? 0 : 1))
                guard channel >= 0 else { continue }
                let count = tile.width * tile.height
                list.appendBE(UInt32(23 + count * sampleBytes))
                list.appendBE(UInt32(depth))
                try PSDStructure.appendRect(rect, to: &list)
                list.appendBE(UInt16(depth))
                list.append(0) // Raw samples
                var plane = Data(count: count * sampleBytes)
                input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    plane.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                        switch depth {
                        case 16:
                            let words = destination.bindMemory(to: UInt16.self)
                            for i in 0..<count {
                                words[i] = bytes.loadUnaligned(fromByteOffset: i * 8 + channel * 2, as: UInt16.self).bigEndian
                            }
                        case 32:
                            let floats = destination.bindMemory(to: UInt32.self)
                            for i in 0..<count {
                                let pixel = bytes.loadUnaligned(fromByteOffset: i * 16, as: SIMD4<Float>.self)
                                let sample = channel == 3 ? pixel.w
                                    : pixel.w > 0 ? clamp(pixel[channel] / pixel.w, -Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude) : 0
                                floats[i] = sample.bitPattern.bigEndian
                            }
                        default:
                            for i in 0..<count { destination[i] = bytes[4 * i + channel] }
                        }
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
