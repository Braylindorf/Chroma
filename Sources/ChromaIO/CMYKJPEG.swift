import ChromaCore
import CoreGraphics
import Foundation
import ImageIO

enum CMYKJPEG {
    static func supportsSize(_ size: IntSize) -> Bool {
        !size.isEmpty && size.width <= UInt16.max && size.height <= UInt16.max
            && (try? FileIO.rasterByteCount(width: size.width, height: size.height, stride: PixelBuffer.bytesPerPixel)) != nil
    }

    static func read(_ data: Data, header: RasterICC.JPEGHeader, source: CGImageSource) throws -> Document {
        guard let frame = header.frame, let scan = header.firstScan else {
            throw IOError.corrupt("missing CMYK JPEG frame or scan")
        }
        guard !header.invalidFrame else { throw IOError.corrupt("invalid JPEG frame component table") }
        guard [0xc0, 0xc1, 0xc2].contains(frame.marker), frame.precision == 8 else {
            throw IOError.unsupportedFormat("this CMYK JPEG encoding")
        }
        guard supportsSize(IntSize(width: frame.width, height: frame.height)) else {
            throw IOError.corrupt("CMYK JPEG dimensions exceed the supported allocation size")
        }
        let transform = header.applicationTransform
        guard !header.invalidTransform, transform == nil || transform == 0 || transform == 2 else {
            throw IOError.corrupt("invalid CMYK JPEG color transform")
        }
        try validateScans(data, from: scan)
        let profile: CMYKProfile
        if let bytes = header.bytes {
            do { profile = try CMYKProfile(bytes: bytes, origin: .embedded) }
            catch { throw IOError.corrupt("invalid CMYK JPEG ICC profile") }
        } else {
            profile = try .generic()
        }

        let (image, properties) = try RasterIO.image(from: source)
        guard image.colorSpace?.model == .cmyk, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.alphaInfo == .none, image.width == frame.width, image.height == frame.height,
              image.bytesPerRow >= image.width * 4 else {
            throw IOError.corrupt("ImageIO did not expose the four CMYK JPEG device channels")
        }
        let byteCount = try FileIO.rasterByteCount(width: image.bytesPerRow, height: image.height, stride: 1)
        guard let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= byteCount,
              let base = CFDataGetBytePtr(pixels) else {
            throw IOError.corrupt("could not decode the CMYK JPEG rows")
        }
        // The provider exposes the stored polarity, including after ImageIO's YCCK-to-CMYK
        // decoding. The APP14 transform defines complementation. Untagged CMYK stores positive ink.
        let complement = transform != nil
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let size = ImageTiles.orientedSize(width: frame.width, height: frame.height, orientation: orientation)
        let stride = image.bytesPerRow
        var raster = CMYKRaster(format: .cmyk8)
        let width = frame.width, height = frame.height
        withExtendedLifetime(pixels) {
            let raw = UnsafeRawPointer(base)
            raster.edit(IntRect(size: size)) { point, _ in
                let (x, y) = ImageTiles.sourcePoint(x: point.x, y: point.y, width: width, height: height, orientation: orientation)
                let start = y * stride + x * 4
                let codes = raw.loadUnaligned(fromByteOffset: start, as: SIMD4<UInt8>.self)
                let inks = complement ? SIMD4<UInt8>(repeating: 255) &- codes : codes
                return CMYKSample(ink: SIMD4<UInt16>(truncatingIfNeeded: inks), alpha: 255)
            }
        }
        var document = Document(size: size, resolution: RasterIO.resolution(properties), inkFormat: .cmyk8, profile: profile)
        if let id = document.activeLayerID {
            document.updateLayer(id) {
                $0.name = "Background"
                $0.locks = [.position]
                $0.content = .inks(raster)
            }
        }
        return document
    }

    /// Find a real EOI across baseline or progressive scans. ImageIO may accept a stream
    /// with its end missing. Stuffed bytes and restart markers do not end entropy data.
    private static func validateScans(_ data: Data, from start: Int) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { throw IOError.corrupt("empty CMYK JPEG") }
            var cursor = start
            var inScan = false
            while cursor < raw.count {
                if inScan {
                    guard let next = memchr(base + cursor, 0xff, raw.count - cursor) else { break }
                    cursor = base.distance(to: UnsafeRawPointer(next))
                }
                guard raw[cursor] == 0xff else { throw IOError.corrupt("invalid CMYK JPEG marker") }
                repeat { cursor += 1 } while cursor < raw.count && raw[cursor] == 0xff
                guard cursor < raw.count else { break }
                let marker = raw[cursor]
                cursor += 1
                if inScan, marker == 0 || (0xd0...0xd7).contains(marker) { continue }
                if marker == 0xd9 { return }
                guard marker != 0xd8, cursor <= raw.count - 2 else { break }
                let length = Int(raw[cursor]) * 256 + Int(raw[cursor + 1])
                guard length >= 2, length <= raw.count - cursor else { break }
                if marker == 0xda {
                    guard length >= 6, (1...4).contains(raw[cursor + 2]),
                          length == 6 + 2 * Int(raw[cursor + 2]) else {
                        throw IOError.corrupt("invalid CMYK JPEG scan header")
                    }
                }
                cursor += length
                inScan = marker == 0xda
            }
            throw IOError.corrupt("truncated CMYK JPEG scans")
        }
    }

    static func write(_ document: Document, options: ExportOptions, to url: URL) throws {
        if let reason = ExportFormat.jpeg.unavailableReason(in: document.colorMode, size: document.size) {
            throw IOError.writeFailed(reason)
        }
        try document.validateInkStack()
        guard let profile = document.cmykProfile else { throw CMYKDocumentError.missingProfile }
        let layout = try RasterExportLayout(opaqueDocument: document, depth: 8)
        try RasterIO.writeImageIO(InkBands(document, region: document.bounds), layout: layout, embedded: profile.bytes,
                                  resolution: document.resolution, format: .jpeg, options: options,
                                  photoMetadata: document.photoMetadata, to: url)
    }
}
