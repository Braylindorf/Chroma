import ChromaCore
import CoreGraphics
import Foundation
import ImageIO

enum CMYKTIFF {
    static func write(_ doc: Document, options: ExportOptions, url: URL) throws {
        try doc.validateInkStack()
        guard options.scale == 1, let profile = doc.cmykProfile, let native = doc.inkFormat else {
            throw IOError.writeFailed("CMYK TIFF requires an ICC profile and actual-size export")
        }
        let format: CMYKFormat = options.sixteenBit ? .cmyk16 : native
        try TIFFStripWriter.write(size: doc.size, colors: 4, alpha: nil, depth: format.depth.rawValue, photometric: 5,
                                  profile: profile.bytes, resolution: doc.resolution,
                                  compression: options.tiffCompression,
                                  xmpPacket: PhotoMetadataIO.export(doc.photoMetadata, options: options)?.xmpPacket,
                                  to: url) { emit in
            var bytes = Data(count: doc.size.width * 5 * format.sampleBytes)
            for y in 0..<doc.size.height {
                try Task.checkCancellation()
                let row = doc.mergedInkRow(at: IntPoint(x: 0, y: y), width: doc.size.width)
                var opaque = true
                bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    for x in row.indices {
                        let sample = row[x].quantized(to: format)
                        opaque = opaque && sample.alpha == format.maximum
                        for c in 0..<5 {
                            let value = c == 4 ? sample.alpha : sample.ink[c]
                            let i = x * 5 + c
                            if format == .cmyk8 { raw[i] = UInt8(value) }
                            else { raw.storeBytes(of: value.bigEndian, toByteOffset: i * 2, as: UInt16.self) }
                        }
                    }
                }
                try emit(bytes, opaque)
            }
        }
    }

    static func read(_ image: CGImage, icc: Data?, properties: [CFString: Any]) throws -> Document {
        let bits = image.bitsPerComponent
        let alpha = image.alphaInfo
        guard bits == 8 || bits == 16, [.last, .none, .premultipliedLast].contains(alpha),
              image.bitsPerPixel == bits * (alpha == .none ? 4 : 5), image.decode == nil,
              !image.bitmapInfo.contains(.floatComponents) else {
            throw IOError.unsupportedFormat("this CMYK TIFF sample layout")
        }
        let format: CMYKFormat = bits == 8 ? .cmyk8 : .cmyk16
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let w = image.width, h = image.height
        let size = ImageTiles.orientedSize(width: w, height: h, orientation: orientation)
        // The native tile always has a coverage plane, even for an opaque four-channel TIFF.
        try RasterIO.checkStorage(size, bytesPerPixel: 5 * format.sampleBytes)
        guard let data = image.dataProvider?.data as Data? else {
            throw IOError.unsupportedFormat("this CMYK TIFF sample layout")
        }
        let channels = alpha == .none ? 4 : 5
        guard image.bytesPerRow >= w * channels * format.sampleBytes, data.count / image.bytesPerRow >= h else {
            throw IOError.corrupt("truncated CMYK TIFF rows")
        }
        let profile: CMYKProfile
        if let icc {
            profile = try CMYKProfile(bytes: icc, origin: .embedded)
        } else { profile = try .generic() }
        var raster = CMYKRaster(format: format)
        let little = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Little
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            raster.edit(IntRect(size: size)) { p, _ in
                let (x,y): (Int,Int) = switch orientation {
                case 2: (w-1-p.x, p.y)
                case 3: (w-1-p.x, h-1-p.y)
                case 4: (p.x, h-1-p.y)
                case 5: (p.y, p.x)
                case 6: (p.y, h-1-p.x)
                case 7: (w-1-p.y, h-1-p.x)
                case 8: (w-1-p.y, p.x)
                default: (p.x, p.y)
                }
                let start = y*image.bytesPerRow+x*channels*format.sampleBytes
                func value(_ c: Int) -> UInt16 {
                    if bits == 8 { return UInt16(raw[start+c]) }
                    let v = raw.loadUnaligned(fromByteOffset: start+c*2, as: UInt16.self)
                    return little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                }
                let a = channels == 5 ? value(4) : format.maximum
                var ink = SIMD4(value(0), value(1), value(2), value(3))
                if alpha == .premultipliedLast, a > 0, a < format.maximum {
                    for c in 0..<4 {
                        ink[c] = UInt16(clamping: (UInt64(ink[c])*UInt64(format.maximum)+UInt64(a)/2)/UInt64(a))
                    }
                }
                return CMYKSample(ink: ink, alpha: a)
            }
        }
        let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
        var doc = Document(size: size, resolution: dpi, inkFormat: format, profile: profile)
        if let id = doc.activeLayerID { doc.updateLayer(id) { $0.name = "Background"; $0.content = .inks(raster) } }
        return doc
    }
}
