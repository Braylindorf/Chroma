import ChromaCore
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import zlib

/// ImageIO can lose disjoint patches after restore-previous in 16-bit APNG. Decode the
/// patches as standalone PNGs and apply their disposal and blend in native sample precision.
final class APNGExact16 {
    private struct Frame {
        let rect: IntRect
        let disposal: UInt8
        let blend: UInt8
        var chunks: [Range<Int>] = []
    }

    private let data: Data
    private let header: Data
    private let globals: Data
    private let size: IntSize
    private let orientation: Int
    private let frames: [Frame]
    private var next = 0
    private var canvas = RasterContent(surface: TiledSurface(format: .rgba16u))

    init?(_ data: Data) throws {
        guard data.starts(with: Exact16PNG.signature), data.count >= 33,
              data[24] == 16, RasterICC.tag(data, 12, "IHDR") else { return nil }
        let width = RasterICC.number(data, 16, 4), height = RasterICC.number(data, 20, 4)
        var sequence = 0
        var globals = Data()
        var count: Int?
        var frames: [Frame] = []
        var cursor = 33
        var hasIDAT = false
        var orientation = 1
        while let chunk = try APNGFrames.chunk(in: data, at: cursor) {
            let start = chunk.body.lowerBound, end = chunk.body.upperBound
            switch chunk.tag {
            case "acTL":
                guard count == nil, !hasIDAT, chunk.body.count == 8 else { throw IOError.corrupt("invalid APNG animation control") }
                let declared = RasterICC.number(data, start, 4)
                guard (1...RasterPages.maximumCount).contains(declared) else { throw IOError.corrupt("invalid APNG frame count") }
                count = declared
            case "fcTL", "fdAT":
                let expected = chunk.tag == "fcTL" ? 26 : 4
                guard count != nil, chunk.body.count >= expected,
                      RasterICC.number(data, start, 4) == sequence else { throw IOError.corrupt("invalid APNG frame sequence") }
                let checksum = data.withUnsafeBytes { raw in
                    crc32(0, raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: cursor + 4), UInt32(chunk.body.count + 4))
                }
                guard Int(checksum) == RasterICC.number(data, end, 4) else { throw IOError.corrupt("bad APNG chunk checksum") }
                sequence += 1
                if chunk.tag == "fcTL" {
                    let w = RasterICC.number(data, start + 4, 4), h = RasterICC.number(data, start + 8, 4)
                    let x = RasterICC.number(data, start + 12, 4), y = RasterICC.number(data, start + 16, 4)
                    let disposal = data[start + 24], blend = data[start + 25]
                    guard chunk.body.count == 26, w > 0, h > 0, x <= width - w, y <= height - h, disposal <= 2, blend <= 1,
                          frames.count < (count ?? 0) else { throw IOError.corrupt("invalid APNG frame bounds") }
                    frames.append(Frame(rect: IntRect(x: x, y: y, width: w, height: h), disposal: disposal, blend: blend))
                } else {
                    guard !frames.isEmpty else { throw IOError.corrupt("APNG frame data has no control") }
                    frames[frames.count - 1].chunks.append((start + 4)..<end)
                }
            case "IDAT":
                guard count != nil else { return nil }
                hasIDAT = true
                if frames.count == 1 { frames[0].chunks.append(chunk.body) }
            case "eXIf":
                if chunk.body.count <= 1 << 20 {
                    let metadata = Data(data[chunk.body])
                    orientation = (try? TIFFDirectory(metadata))?.short(274, in: metadata) ?? 1
                }
            case "IEND":
                break
            default:
                if !hasIDAT { globals.append(data[cursor..<(end + 4)]) }
            }
            cursor = end + 4
            if chunk.tag == "IEND" { break }
        }
        guard let count else { return nil }
        guard frames.count == count, frames.allSatisfy({ !$0.chunks.isEmpty }) else {
            throw IOError.corrupt("incomplete APNG frames")
        }
        self.data = data
        header = Data(data[24..<29])
        self.globals = globals
        size = IntSize(width: width, height: height)
        self.orientation = orientation
        self.frames = frames
    }

    private func patch(_ frame: Frame) -> Data {
        var dimensions = Data()
        dimensions.appendBE(UInt32(frame.rect.width))
        dimensions.appendBE(UInt32(frame.rect.height))
        dimensions.append(header)
        var png = Exact16PNG.signature
        png.append(Exact16PNG.chunk("IHDR", dimensions))
        png.append(globals)
        for chunk in frame.chunks { png.append(Exact16PNG.chunk("IDAT", Data(data[chunk]))) }
        png.append(Exact16PNG.chunk("IEND", Data()))
        return png
    }

    func read(_ index: Int) throws -> Document? {
        guard frames.indices.contains(index) else { return nil }
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
        if next > index {
            next = 0
            canvas = RasterContent(surface: TiledSurface(format: .rgba16u))
        }
        while next <= index {
            try Task.checkCancellation()
            let frame = frames[next]
            guard var document = try Exact16PNG.read(patch(frame)),
                  let raster = document.activeLayer?.raster, let id = document.activeLayerID else { return nil }
            let before = frame.disposal == 2 ? canvas : nil
            if frame.rect == IntRect(size: size), frame.blend == 0 {
                canvas = raster
            } else {
                canvas.editExact16(in: frame.rect) { point, previous in
                    let source = raster.exact16Pixel(at: point - frame.rect.origin) ?? .zero
                    return frame.blend == 0 ? source : Self.over(source, previous)
                }
            }
            let output = canvas
            if let before { canvas = before }
            if frame.disposal == 1 { canvas.surface.clear(frame.rect) }
            next += 1
            if next > index {
                let orientedSize = ImageTiles.orientedSize(width: size.width, height: size.height, orientation: orientation)
                document.size = orientedSize
                var picture = output
                if (2...8).contains(orientation) {
                    picture = RasterContent(surface: TiledSurface(format: .rgba16u))
                    picture.editExact16(in: IntRect(size: orientedSize)) { point, _ in
                        let (x, y) = ImageTiles.sourcePoint(x: point.x, y: point.y, width: size.width,
                                                           height: size.height, orientation: orientation)
                        return output.exact16Pixel(at: IntPoint(x: x, y: y)) ?? .zero
                    }
                }
                document.updateLayer(id) { $0.content = .pixels(picture) }
                return document
            }
        }
        return nil
    }

    private static func over(_ front: SIMD4<UInt16>, _ back: SIMD4<UInt16>) -> SIMD4<UInt16> {
        let maxCode: UInt64 = 65_535
        let frontWeight = UInt64(front.w) * maxCode
        let backWeight = UInt64(back.w) * (maxCode - UInt64(front.w))
        let total = frontWeight + backWeight
        guard total != 0 else { return .zero }
        var result = front
        for channel in 0..<3 {
            let sum = UInt64(front[channel]) * frontWeight + UInt64(back[channel]) * backWeight
            result[channel] = UInt16((sum + total / 2) / total)
        }
        result.w = UInt16((total + maxCode / 2) / maxCode)
        return result
    }

    @TaskLocal static var didDecodeThumbnailPatch: (@Sendable (Int) -> Void)?

    /// Retained bitmap bytes for one chooser, including the working canvas and all checkpoints.
    static let thumbnailCacheByteLimit = 4 << 20
    private var preview: Preview?
    var thumbnailCacheBytes: Int { preview?.bytes ?? 0 }

    /// Each saved canvas is the input to its numbered frame, after the preceding disposal.
    private final class Preview {
        let maxPixels: Int
        let context: CGContext
        let interval: Int
        private(set) var next = 0
        private(set) var bytes: Int
        private var checkpoints: [Int: CGImage] = [:]

        init?(maxPixels: Int, width: Int, height: Int, count: Int) {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            self.maxPixels = maxPixels
            self.context = context
            bytes = context.bytesPerRow * height
            // Spread checkpoints across long animations, leaving one slot for the working canvas.
            let capacity = APNGExact16.thumbnailCacheByteLimit / bytes
            guard capacity > 0 else { return nil }
            interval = max(8, (count + capacity - 1) / capacity)
        }

        func seek(to index: Int, bounds: CGRect) {
            if next == index { return }
            var start = index / interval * interval
            while start > 0 && checkpoints[start] == nil { start -= interval }
            if (next > index || start > next), let checkpoint = checkpoints[start] {
                context.setBlendMode(.copy)
                context.draw(checkpoint, in: bounds)
                next = start
            } else if next > index {
                context.clear(bounds)
                next = 0
            }
        }

        func advance(count: Int) {
            next += 1
            if next < count, next.isMultiple(of: interval), checkpoints[next] == nil,
               let image = context.makeImage(), bytes + image.bytesPerRow * image.height <= APNGExact16.thumbnailCacheByteLimit {
                checkpoints[next] = image
                bytes += image.bytesPerRow * image.height
            }
        }
    }

    func thumbnail(_ index: Int, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled, frames.indices.contains(index), (1...256).contains(maxPixels) else { return nil }
        let scale = min(1, Double(maxPixels) / Double(max(size.width, size.height)))
        let width = max(1, Int((Double(size.width) * scale).rounded()))
        let height = max(1, Int((Double(size.height) * scale).rounded()))
        if preview?.maxPixels != maxPixels {
            preview = Preview(maxPixels: maxPixels, width: width, height: height, count: frames.count)
        }
        guard let preview else { return nil }
        let context = preview.context
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        preview.seek(to: index, bounds: bounds)
        while preview.next <= index {
            if Task.isCancelled { return nil }
            let i = preview.next
            let frame = frames[i]
            let rect = CGRect(x: Double(frame.rect.x) * scale, y: Double(height) - Double(frame.rect.maxY) * scale,
                              width: Double(frame.rect.width) * scale, height: Double(frame.rect.height) * scale)
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceThumbnailMaxPixelSize: max(1, Int(max(rect.width, rect.height).rounded(.up)))] as CFDictionary
            guard let source = CGImageSourceCreateWithData(patch(frame) as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            Self.didDecodeThumbnailPatch?(i)
            let previous = frame.disposal == 2 ? context.makeImage() : nil
            guard !Task.isCancelled, frame.disposal != 2 || previous != nil else { return nil }
            // Complete drawing and disposal together, even for the requested frame.
            context.setBlendMode(frame.blend == 0 ? .copy : .normal)
            context.draw(thumbnail, in: rect)
            let image = i == index ? context.makeImage() : nil
            if frame.disposal == 1 { context.clear(rect) }
            if let previous {
                context.setBlendMode(.copy)
                context.draw(previous, in: bounds)
            }
            preview.advance(count: frames.count)
            if let image {
                guard !Task.isCancelled else { return nil }
                guard (2...8).contains(orientation) else { return image }
                let rotated = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
                return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(rotated, from: rotated.extent)
            }
        }
        return nil
    }
}
