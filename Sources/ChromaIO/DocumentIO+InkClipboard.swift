import ChromaCore
import Foundation

extension DocumentIO {
    /// Version 1 stores a big-endian header, ICC bytes and sparse native (little-endian) tile planes.
    /// Offsets place the tile grid relative to the cropped image’s top left.
    package static func encodeInkClipboard(_ input: Document) throws -> Data {
        guard let profile = input.cmykProfile, let raster = input.activeLayer?.inkRaster else {
            throw IOError.writeFailed("the clipboard has no CMYK plates")
        }
        try checkedInkClipboardSize(input.size, format: raster.format)
        let bounds = input.bounds
        let profileSize = profile.bytes.count
        let bytesPerTile = 8 + raster.format.byteCount
        let tiles = raster.tiles.filter { $0.value.hasSamples && TiledSurface.tileRect($0.key).offset(by: raster.offset).intersects(bounds) }
        guard (128...inkClipboardProfileLimit).contains(profileSize),
              let x = Int32(exactly: raster.offset.x), let y = Int32(exactly: raster.offset.y),
              !tiles.isEmpty, tiles.count <= FileIO.maximumRasterBytes / bytesPerTile,
              tiles.keys.allSatisfy({ Int32(exactly: $0.x) != nil && Int32(exactly: $0.y) != nil }) else {
            throw IOError.writeFailed("the CMYK clipboard image exceeds the supported size")
        }

        var data = Data(capacity: 32 + profileSize + tiles.count * bytesPerTile)
        data.appendTag("CINK")
        data.appendBE(UInt16(1))
        data.appendBE(UInt16(raster.format.depth.rawValue))
        data.appendBE(UInt32(input.size.width))
        data.appendBE(UInt32(input.size.height))
        data.appendBE(x)
        data.appendBE(y)
        data.appendBE(UInt32(profileSize))
        data.appendBE(UInt32(tiles.count))
        data.append(profile.bytes)
        for (coord, tile) in tiles {
            try Task.checkCancellation()
            data.appendBE(Int32(coord.x))
            data.appendBE(Int32(coord.y))
            tile.storage.withBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Checks dimensions, lengths and the complete tile table before allocating native planes.
    package static func decodeInkClipboard(_ data: Data) throws -> Document {
        let invalid = IOError.corrupt("invalid CMYK clipboard image")
        var reader = ByteReader(data)
        guard try reader.tag() == "CINK", try reader.u16() == 1 else { throw invalid }
        let format: CMYKFormat
        switch try reader.u16() {
        case 8: format = .cmyk8
        case 16: format = .cmyk16
        default: throw invalid
        }
        let size = try IntSize(width: reader.u32(), height: reader.u32())
        try checkedInkClipboardSize(size, format: format)
        let offset = try IntPoint(x: reader.i32(), y: reader.i32())
        let profileSize = try reader.u32(), tileCount = try reader.u32()
        let bytesPerTile = 8 + format.byteCount
        guard (128...inkClipboardProfileLimit).contains(profileSize), profileSize <= reader.remaining,
              tileCount > 0, tileCount <= FileIO.maximumRasterBytes / bytesPerTile,
              reader.remaining - profileSize == tileCount * bytesPerTile else { throw invalid }

        let profileOffset = reader.offset
        try reader.skip(profileSize)
        let tiles = reader
        let bounds = IntRect(size: size)
        var seen = Set<TileCoord>()
        for _ in 0..<tileCount {
            let coord = try TileCoord(x: reader.i32(), y: reader.i32())
            guard TiledSurface.tileRect(coord).offset(by: offset).intersects(bounds),
                  seen.insert(coord).inserted else { throw invalid }
            try reader.skip(format.byteCount)
        }
        let profile = try CMYKProfile(bytes: Data(data[profileOffset..<(profileOffset + profileSize)]), origin: .embedded)

        var raster = CMYKRaster(format: format, at: offset)
        reader = tiles
        for _ in 0..<tileCount {
            try Task.checkCancellation()
            let coord = try TileCoord(x: reader.i32(), y: reader.i32())
            let start = reader.offset - data.startIndex
            var tile = CMYKTile(format: format)
            tile.editPlanes { inks, alpha in
                data.withUnsafeBytes { bytes in
                    let split = start + inks.count
                    inks.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[start..<split]))
                    alpha.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[split..<(split + alpha.count)]))
                }
            }
            try reader.skip(format.byteCount)
            raster.setTile(tile, at: coord)
        }
        // Tile padding cannot add marks outside the declared clipboard image.
        raster.clip(to: bounds)
        var doc = Document(size: size, inkFormat: format, profile: profile)
        if let id = doc.activeLayerID { doc.updateLayer(id) { $0.content = .inks(raster) } }
        return doc
    }

    /// A tagged RGB proof for applications that read standard pasteboard images.
    package static func encodeInkClipboardProof(_ source: Document, settings: InkConversionSettings) throws -> Data {
        let profile = WorkingColorProfile.sRGB
        let proof = try source.convertedFromInksExactly(to: profile, mode: .rgb, depth: source.bitDepth, settings: settings)
        guard let raster = proof.activeLayer?.raster else { throw IOError.writeFailed("could not proof the clipboard image") }
        if proof.bitDepth == .sixteen {
            return try encodeExact16Clipboard(raster, size: proof.size, mode: .rgb, profile: profile)
        }
        guard let png = encodePNG(raster.read(documentRect: proof.bounds), workingProfile: profile) else {
            throw IOError.writeFailed("could not encode the clipboard PNG")
        }
        return png
    }

    private static let inkClipboardProfileLimit = 16 * 1024 * 1024

    private static func checkedInkClipboardSize(_ size: IntSize, format: CMYKFormat) throws {
        guard !size.isEmpty, size.width <= 100_000, size.height <= 100_000 else {
            throw IOError.corrupt("invalid CMYK clipboard dimensions")
        }
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: format.sampleBytes * 5)
    }
}
