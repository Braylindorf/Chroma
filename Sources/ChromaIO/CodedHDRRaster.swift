import ChromaCore
import CoreGraphics
import Foundation
import PrismColorCore
import simd

/// An HDR still whose container describes the nonlinear device codes instead of carrying an ICC.
struct CodedHDRRaster: Sendable {
    let encoding: RGBEncoding
    let space: String
    let isHEIF: Bool

    var pq: Bool { encoding.tone.transfer == .pq }

    func document(from image: CGImage, depth: Int, orientation: Int, resolution: Double) throws -> Document? {
        let size = ImageTiles.orientedSize(width: image.width, height: image.height, orientation: orientation)
        try HDRRaster.checkSize(size, coded: true)
        guard let samples = try Samples(image, depth: depth, pq: pq, isHEIF: isHEIF) else { return nil }
        let tone = encoding.tone
        let primaries = simd_double3x3(columns: (encoding.red.xyz(), encoding.green.xyz(), encoding.blue.xyz()))
        let luminance = primaries.inverse * tone.white.xyz()
        let chromaticities = HDRChromaticities(red: encoding.red, green: encoding.green, blue: encoding.blue, white: tone.white)
        let profile = try chromaticities.profile(name: "Linear " + space, origin: .embedded)

        // ITU-R BT.2408 §2 uses 203 cd/m² as HDR reference white. PrismColor's ST 2084 EOTF
        // returns cd/m². Its HLG inverse OETF returns relative scene light; apply the
        // zero-black BT.2100 reference OOTF (1000 cd/m², gamma 1.2) in the signal's primaries.
        let referenceWhite = 203.0
        let hlgPeak = 1000.0
        let hlgGamma = 1.2
        let transfer = tone.transfer
        let surface = ImageTiles.makeSurface(size: size, format: .rgba32f) { rect, output in
            let target = output.bindMemory(to: SIMD4<Float>.self)
            samples.data.withUnsafeBytes { input in
                for y in 0..<rect.height {
                    for x in 0..<rect.width {
                        let (sx, sy) = ImageTiles.sourcePoint(x: rect.x + x, y: rect.y + y, width: samples.width,
                                                             height: samples.height, orientation: orientation)
                        let (rgb, alpha) = samples.pixel(in: input, x: sx, y: sy)
                        var light = SIMD3(transfer.decode(rgb.x), transfer.decode(rgb.y), transfer.decode(rgb.z))
                        if transfer == .hlg {
                            light *= hlgPeak * pow(max(0, simd_dot(luminance, light)), hlgGamma - 1)
                        }
                        light *= alpha / referenceWhite
                        target[y * Tile.size + x] = SIMD4(Float(light.x), Float(light.y), Float(light.z), Float(alpha))
                    }
                }
            }
        }
        var result = HDRRaster.document(size: size, profile: profile, surface: surface)
        result.resolution = resolution
        return result
    }

    // ImageIO can report a complete HEIC but return nil when concurrent providers
    // materialize their pixels. Serialize only that copy, never the tile conversion.
    private static let heifLock = NSLock()

    static func heifSamples(_ copy: () -> CFData?) throws -> CFData {
        try heifLock.withLock {
            // An unrelated decode can still temporarily occupy the decoder.
            guard let bytes = copy() ?? copy() else {
                throw IOError.unsupportedFormat("reading this image’s HDR samples with the macOS decoder")
            }
            return bytes
        }
    }

    /// Only reads unsigned, unassociated samples from the decoder's provider.
    /// RGB must still carry an HDR transfer. PNG Gray providers carry the original
    /// integer Gray codes but can have a generic Gray color-space handle.
    private struct Samples: Sendable {
        enum Layout: Sendable {
            case bytes(reverse: Bool)
            case words(bigEndian: Bool)
            case rgb101010(bigEndian: Bool)
            case packedGray(bits: Int)
            case palette(bits: Int, table: [UInt8])
        }

        let layout: Layout
        let data: Data
        let width, height, stride, pixelBytes, channels: Int
        let first, opaque: Bool

        init?(_ image: CGImage, depth: Int, pq: Bool, isHEIF: Bool) throws {
            guard let space = image.colorSpace, image.decode == nil, !image.bitmapInfo.contains(.floatComponents)
            else { return nil }
            let channels: Int
            switch space.model {
            case .rgb:
                guard CGColorSpaceUsesITUR_2100TF(space), CGColorSpaceIsPQBased(space) == pq else { return nil }
                channels = 3
            case .monochrome, .indexed: channels = 1
            default: return nil
            }

            let opaque: Bool
            let first: Bool
            switch image.alphaInfo {
            case .none, .noneSkipLast: (opaque, first) = (true, false)
            case .noneSkipFirst: (opaque, first) = (true, true)
            case .first: (opaque, first) = (false, true)
            case .last: (opaque, first) = (false, false)
            default: return nil
            }
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            let bits = image.bitsPerComponent
            let pixelBits = image.bitsPerPixel
            let fields = channels + (image.alphaInfo == .none ? 0 : 1)
            let layout: Layout
            switch (image.pixelFormatInfo, bits) {
            case (.packed, _) where space.model == .indexed:
                guard [1, 2, 4, 8].contains(bits), image.alphaInfo == .none, pixelBits == bits,
                      let table = space.colorTable, table.count.isMultiple(of: 3), !table.isEmpty else { return nil }
                layout = .palette(bits: bits, table: table)
            case (.RGB101010, 10) where depth == 10 && channels == 3 && pixelBits == 32 && first && opaque:
                layout = .rgb101010(bigEndian: order == .byteOrder32Big)
            case (.packed, 16) where [10, 12, 16].contains(depth) && pixelBits == 16 * fields:
                // ImageIO can expose deep samples as full-scale 16-bit integer components.
                layout = .words(bigEndian: order == .byteOrder16Big)
            case (.packed, 8) where depth <= 8 && pixelBits == 8 * fields:
                layout = .bytes(reverse: fields == 4 && order == .byteOrder32Little)
            case (.packed, 1), (.packed, 2), (.packed, 4):
                guard depth == bits, channels == 1, image.alphaInfo == .none, pixelBits == bits else { return nil }
                layout = .packedGray(bits: bits)
            default: return nil
            }
            let stride = image.bytesPerRow
            let (rowBits, overflow) = image.width.multipliedReportingOverflow(by: pixelBits)
            guard !overflow, rowBits <= Int.max - 7, stride > 0, stride >= (rowBits + 7) / 8 else { return nil }
            let bytes: CFData
            if isHEIF {
                bytes = try heifSamples { image.dataProvider?.data }
            } else {
                guard let data = image.dataProvider?.data else { return nil }
                bytes = data
            }
            guard CFDataGetLength(bytes) / stride >= image.height else {
                throw IOError.corrupt("truncated HDR image samples")
            }
            self.layout = layout
            self.data = bytes as Data
            self.width = image.width
            self.height = image.height
            self.stride = stride
            self.pixelBytes = pixelBits / 8
            self.channels = channels
            self.first = first
            self.opaque = opaque
        }

        func pixel(in input: UnsafeRawBufferPointer, x: Int, y: Int) -> (SIMD3<Double>, Double) {
            let offset = y * stride + x * pixelBytes
            func unpacked(_ code: (Int) -> Double) -> (SIMD3<Double>, Double) {
                let red = first ? 1 : 0
                let r = code(red)
                let rgb = channels == 1 ? SIMD3(repeating: r) : SIMD3(r, code(red + 1), code(red + 2))
                return (rgb, opaque ? 1 : code(first ? 0 : channels))
            }
            func packedCode(bits: Int) -> Int {
                let position = x * bits
                return Int(input[y * stride + position / 8]) >> (8 - bits - position % 8) & ((1 << bits) - 1)
            }
            switch layout {
            case .rgb101010(let big):
                let raw = input.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let word = big ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
                let code = SIMD3(word >> 20 & 1023, word >> 10 & 1023, word & 1023)
                return (SIMD3(Double(code.x), Double(code.y), Double(code.z)) / 1023, 1)
            case .packedGray(let bits):
                return (SIMD3(repeating: Double(packedCode(bits: bits)) / Double((1 << bits) - 1)), 1)
            case .palette(let bits, let table):
                let index = packedCode(bits: bits) * 3
                guard index + 2 < table.count else { return (.zero, 1) }
                return (SIMD3(Double(table[index]), Double(table[index + 1]), Double(table[index + 2])) / 255, 1)
            case .bytes(let reverse):
                return unpacked { component in
                    Double(input[offset + (reverse ? 3 - component : component)]) / 255
                }
            case .words(let big):
                return unpacked { component in
                    let raw = input.loadUnaligned(fromByteOffset: offset + component * 2, as: UInt16.self)
                    return Double(big ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)) / 65535
                }
            }
        }
    }
}
