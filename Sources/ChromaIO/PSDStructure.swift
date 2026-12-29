import ChromaCore
import Foundation

/// A PSD that needs a different destination. No other write failure can offer this retry.
package enum PSDSizeLimit: LocalizedError {
    case bytes, dimensions

    package static func requiresPSB(_ size: IntSize) -> Bool {
        max(size.width, size.height) > 30_000
    }

    package var errorDescription: String? {
        switch self {
        case .bytes: "PSD files can be up to 2 GiB. Choose PSB to save a larger file."
        case .dimensions: "PSD files can be up to 30,000 pixels wide or tall. Choose PSB to save a larger image."
        }
    }

    static func check(_ end: UInt64, large: Bool) throws {
        if !large, end > DocumentIO.psdByteLimit { throw Self.bytes }
    }
}

extension DocumentIO {
    /// Tests can lower the byte ceiling for an individual write.
    @TaskLocal package static var psdByteLimit: UInt64 = 1 << 31
}

enum PSDStructure {
    static let maximumGroupDepth = LayerTreeStack.maximumDepth

    /// Version Info resource 1057. Chroma file version 1 used a set bit for a linked mask.
    static func versionInfo(fileVersion: UInt32) -> Data {
        var version = Data()
        version.appendBE(UInt32(1))
        version.append(1) // The merged image is always written.
        version.appendUnicode("Chroma") // The writer.
        version.appendUnicode("Chroma") // The reader.
        version.appendBE(fileVersion)
        return version
    }

    static let keys = [
        "pass", "norm", "diss", "dark", "mul ", "idiv", "lbrn", "dkCl",
        "lite", "scrn", "div ", "lddg", "lgCl", "over", "sLit", "hLit", "vLit",
        "lLit", "pLit", "hMix", "diff", "smud", "fsub", "fdiv", "hue ", "sat ", "colr", "lum "
    ]
    static let blendModes = Dictionary(uniqueKeysWithValues: BlendMode.allCases.map { (key($0), $0) })

    /// Layer numbers for records in file order, without the sign bit. The first record keeps a proposed number. Records
    /// without one, and later ones with the same, take the lowest numbers that are free. Reading and writing share this, so
    /// a file and its copies number their layers alike.
    static func layerNumbers(_ proposed: [UInt32]) -> [UInt32] {
        let proposed = proposed.map { $0 & 0x7FFF_FFFF }
        var taken = Set(proposed), kept: Set<UInt32> = [], free: UInt32 = 1
        return proposed.map { number in
            if number != 0, kept.insert(number).inserted { return number }
            while !taken.insert(free).inserted { free += 1 }
            return free
        }
    }

    static let knockouts: [LayerKnockout: UInt8] = [.none: 0, .shallow: 1, .deep: 2]

    /// Whether a layer cuts to the document's Background, whose standing a written PSD doesn't state, or combines a knockout
    /// with clipping, effects or an adjustment, where the composite may differ from the one in the file.
    static func approximatesKnockout(_ layers: [Layer], nested: Bool = false) -> Bool {
        layers.indices.contains { index in
            let layer = layers[index], isBase = index + 1 < layers.count && layers[index + 1].isClippingMask
            if layer.knockout != .none, layer.knockout == .deep || !nested || layer.isClippingMask || isBase || layer.activeKnockout == .none {
                return true
            }
            return approximatesKnockout(layer.children ?? [], nested: true)
        }
    }

    static func key(_ mode: BlendMode) -> String { keys[Int(mode.shaderIndex)] }

    static func rect(_ reader: inout ByteReader) throws -> IntRect {
        let top = try reader.i32(), left = try reader.i32()
        let bottom = try reader.i32(), right = try reader.i32()
        guard bottom >= top, right >= left else { throw IOError.corrupt("invalid PSD layer bounds") }
        return IntRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func appendRect(_ rect: IntRect, to data: inout Data) throws {
        for value in [rect.minY, rect.minX, rect.maxY, rect.maxX] {
            guard let field = Int32(exactly: value) else { throw IOError.writeFailed("PSD layer bounds exceed 32 bits") }
            data.appendBE(field)
        }
    }

    /// Tests lower this to reach the limits below with small rasters.
    @TaskLocal static var maximumRasterBytes = FileIO.maximumRasterBytes

    /// The writer and the reader share this limit, so a layer that saves also opens. Layers decode in bands, so
    /// 32-bit layers may cover as many pixels as 16-bit ones, although they take twice the memory. The merged image
    /// has the same limit when a file has no layer records, because the document then reopens from it.
    static func checkLayerRaster(_ size: IntSize, format: PixelFormat) throws {
        let stride = min(format.bytesPerPixel, PixelBuffer.bytesPerPixel)
        try checkRaster(size, stride: stride)
        // Even a single opaque row can retain an entire row of nonuniform tiles.
        // Use the layer's own bounds, so a sparse document may still have a large canvas.
        if !size.isEmpty { try RasterIO.checkStorage(size, bytesPerPixel: stride) }
    }

    /// A mask is contiguous. Decode as few as one row at a time, at the stored depth.
    @TaskLocal static var maximumMaskBandBytes = 64 << 20

    static func checkMask(_ size: IntSize, depth: Int = 8) throws {
        try checkRaster(size, stride: 1)
        guard size.isEmpty || PSDChannels.rowBytes(width: size.width, depth: depth) <= maximumMaskBandBytes else {
            throw IOError.tooLarge
        }
    }

    private static func checkRaster(_ size: IntSize, stride: Int) throws {
        let bytes = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: stride)
        guard bytes <= maximumRasterBytes else { throw IOError.tooLarge }
    }

    static func alphaByte(_ opacity: Float) -> UInt8 { UInt8((RasterIO.unit(opacity) * 255).rounded()) }

    static func transparencyKey(depth: Int) -> String {
        switch depth {
        case 16: "Mt16"
        case 32: "Mt32"
        default: "Mtrn"
        }
    }

    static func nextTaggedBlock(_ source: inout ByteReader, large: Bool, alignment: Int) throws -> (String, ByteReader)? {
        // Short remainder is padding. Several writers also leave four-byte zero placeholders.
        while source.remaining >= 4 {
            let signature = try source.tag()
            guard signature != "\0\0\0\0" else { continue }
            guard signature == "8BIM" || signature == "8B64" else {
                throw IOError.corrupt("invalid PSD tagged block signature")
            }
            let key = try source.tag()
            let longKeys: Set<String> = ["LMsk", "Lr16", "Lr32", "Layr", "Mt16", "Mt32", "Mtrn", "Alph",
                                         "FMsk", "lnk2", "FEid", "FXid", "PxSD", "lnk3", "lnkE"]
            let length = try signature == "8B64" || large && longKeys.contains(key) ? source.u64() : source.u32()
            let block = try source.section(length)
            // Some writers omit the final padding at the end of the enclosing section.
            let padding = (alignment - length % alignment) % alignment
            try source.skip(min(padding, source.remaining))
            return (key, block)
        }
        return nil
    }

    static func appendLength(_ length: Int, large: Bool, to data: inout Data) throws {
        if large { data.appendBE(UInt64(length)) }
        else if let length = UInt32(exactly: length) { data.appendBE(length) }
        else { throw IOError.writeFailed("PSD section exceeds 4 GiB") }
    }

    static func appendTaggedBlock(_ key: String, _ body: Data, to data: inout Data, alignment: Int = 2,
                                  large: Bool = false) throws {
        data.appendTag(large ? "8B64" : "8BIM")
        data.appendTag(key)
        // Layer records count the final even-byte pad. Global records align outside the declared length.
        let padding = (alignment - body.count % alignment) % alignment
        try appendLength(body.count + (alignment == 2 ? padding : 0), large: large, to: &data)
        data.append(body)
        data.append(contentsOf: repeatElement(0, count: padding))
    }
}
