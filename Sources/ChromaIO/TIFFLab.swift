import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import PrismColorApple
import PrismColorCore

enum TIFFLab {
    /// Exposes Lab sample codes to ImageIO under a temporary RGB photometric tag. This lets the
    /// platform decompress strips and tiles without running its implicit Lab color conversion.
    static func read(_ data: Data, profile: (BitDepth) -> WorkingColorProfile,
                     settings: InkConversionSettings, page: TIFFDirectory? = nil) throws -> Document? {
        let directory = try page ?? TIFFDirectory(data)
        func number(_ start: Int, _ count: Int) -> Int {
            RasterICC.number(data, start, count, little: directory.little)
        }
        guard let photo = directory.fields.first(where: { number($0, 2) == 262 }),
              number(photo + 2, 2) == 3, number(photo + 4, directory.width) == 1 else { return nil }
        let photoValue = photo + 4 + directory.width
        let encoding: LabEncoding
        switch number(photoValue, 2) {
        case 8: encoding = .tiffCIELab
        case 9: encoding = .tiffICCLab
        default: return nil
        }

        func field(_ tag: Int) -> Int? { directory.fields.first { number($0, 2) == tag } }
        let compression = field(259).map { number($0 + 4 + directory.width, 2) } ?? 1
        guard compression != 6, compression != 7 else {
            throw IOError.unsupportedFormat("JPEG-compressed Lab TIFF")
        }
        var edits: [Int: [UInt8]] = [:]
        func setShort(_ at: Int, _ value: Int) { edits[at] = directory.bytes(value, count: 2) }
        setShort(photoValue, 2)
        // Hide the original profile from the decoder. The file's photometric tag specifies the Lab coding.
        if let icc = field(34675) { setShort(icc, 65000) }
        let extra = field(338).map { number($0 + 4 + directory.width, 2) }
        let associated = extra == 1
        if associated, let alpha = field(338) { setShort(alpha + 4 + directory.width, 2) }

        guard let input = directory.source(in: data, edits: edits),
              let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let image = CGImageSourceCreateImageAtIndex(input, 0, nil),
              [8, 16].contains(image.bitsPerComponent), image.colorSpace?.model == .rgb,
              !image.bitmapInfo.contains(.floatComponents) else {
            throw IOError.unsupportedFormat("this Lab TIFF sample layout")
        }
        let wide = image.bitsPerComponent == 16
        let depth: BitDepth = wide ? .sixteen : .eight
        let format = ColorMode.lab.pixelFormat(for: depth)
        let working = profile(depth)
        try working.requireRGB(.openPreserving, depth: depth)
        let transform = try LabConversion(profile: working.apple, direction: .labToDevice, options: settings.options())
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let size = ImageTiles.orientedSize(width: image.width, height: image.height, orientation: orientation)
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: format.bytesPerPixel)
        let planar = wide ? try Planar16TIFF.alpha(in: data, size: .init(width: image.width, height: image.height),
                                                  gray: false, page: directory, unassociated: associated) : nil
        guard extra == nil || planar != nil || [.first, .last].contains(image.alphaInfo),
              var surface = try ImageTiles.decodedSamples(image, size: size, orientation: orientation, format: format,
                                                          planarAlpha: planar) else {
            throw IOError.unsupportedFormat("Lab TIFF without accessible straight sample codes")
        }

        func decode<T: FixedWidthInteger & UnsignedInteger & SIMDScalar & Sendable>(
            _ type: T.Type, unpack: @escaping @Sendable (SIMD3<T>) -> Lab,
            convert: @escaping @Sendable ([T]) throws -> [T]
        ) throws -> TiledSurface {
            let bounds = IntRect(size: size)
            let coordinates = Array(surface.tiles.keys)
            for coord in coordinates {
                try Task.checkCancellation()
                guard let input = surface.tiles[coord] else { continue }
                let rect = TiledSurface.tileRect(coord).intersection(bounds)
                let result = try input.withUnsafeBytes { bytes in
                    let pixels = bytes.bindMemory(to: SIMD4<T>.self)
                    return try LabFileSamples.tile(in: rect, format: format, samples: { x, y in
                        pixels[(y % Tile.size) * Tile.size + x % Tile.size]
                    }, convert: { codes, alpha in
                        guard associated else { return try convert(codes) }
                        var lab = [Float]()
                        lab.reserveCapacity(codes.count)
                        for i in alpha.indices {
                            let j = i * 3
                            let value = alpha[i] == 0 ? Lab.zero
                                : unpack(SIMD3(codes[j], codes[j + 1], codes[j + 2])) * (Double(T.max) / Double(alpha[i]))
                            lab.append(contentsOf: [Float(value.x), Float(value.y), Float(value.z)])
                        }
                        return try transform.convert(lab).map { T((RasterIO.unit($0) * Float(T.max)).rounded()) }
                    })
                }
                surface.setTile(result.uniformPixelBits == 0 ? nil : result, at: coord)
            }
            return surface
        }
        let decoded: TiledSurface
        if wide {
            decoded = try decode(UInt16.self, unpack: encoding.decode) { try transform.convert16($0, encoding: encoding) }
        } else {
            decoded = try decode(UInt8.self, unpack: encoding.decode) { try transform.convert8($0, encoding: encoding) }
        }
        let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? properties[kCGImagePropertyDPIHeight] as? Double ?? 72
        var background = Layer(name: "Background", content: .pixels(RasterContent(surface: decoded)))
        background.locks = [.position]
        var document = Document(size: size, resolution: dpi.isFinite && dpi > 0 ? dpi : 72,
                                workingProfile: working, pixelFormat: format, layers: [background])
        document.colorMode = .lab
        document.bitDepth = depth
        return document
    }

    static func outputProfile(_ options: ExportOptions) throws -> Data? {
        options.embedColorProfile ? try AppleProfile.named(CGColorSpace.genericLab).profile.bytes : nil
    }

    static func write(_ source: any CompositeBandSource, profile: WorkingColorProfile, resolution: Double?,
                      depth: Int, options: ExportOptions, xmpPacket: Data? = nil, to url: URL) throws {
        let transform = try LabConversion(profile: profile.apple, direction: .deviceToLab, options: options.labConversion.options())
        let labProfile = try outputProfile(options)
        try TIFFStripWriter.write(size: source.size, colors: 3, alpha: nil, depth: depth, photometric: 8,
                                  profile: labProfile, resolution: resolution ?? 72, compression: options.tiffCompression,
                                  xmpPacket: xmpPacket, to: url) { emit in
            var row = 0
            while row < source.size.height {
                try Task.checkCancellation()
                try source.withBand(containing: row) { band in
                    let width = source.size.width
                    let opaque = band.isOpaque(width: width)
                    let batch = max(1, min(64, (1 << 20) / (width * 16)))
                    for start in stride(from: row, to: band.rows.upperBound, by: batch) {
                        let rows = start..<min(start + batch, band.rows.upperBound)
                        let bytes = try LabFileSamples.encode(width: width, rows: rows, depth: depth,
                                                              encoding: .tiffCIELab, transform: transform) { x, y in
                            RGBA(premultiplied: band.pixel(x: x, y: y))
                        }
                        try emit(bytes, opaque)
                    }
                    row = band.rows.upperBound
                }
            }
        }
    }
}
