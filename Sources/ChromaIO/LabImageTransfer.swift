import ChromaCore
import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCore

/// Holds the source's D50 Lab codes until the destination profile and conversion options are known.
struct LabImageTransfer {
    let destination: WorkingColorProfile
    let settings: InkConversionSettings

    func document(size: IntSize, samples: @escaping (Int, Int) -> SIMD4<Double>) throws -> Document {
        try document(size: size, samplesForRows: { _ in samples })
    }

    func checkStorage(_ size: IntSize) throws {
        try RasterIO.checkStorage(size, bytesPerPixel: PixelFormat.rgba32f.bytesPerPixel)
    }

    func document(size: IntSize, samplesForRows: (Range<Int>) throws -> (Int, Int) -> SIMD4<Double>) throws -> Document {
        try checkStorage(size)
        let transform = try LabConversion(profile: destination.apple, direction: .labToDevice,
                                          options: settings.options(separatingRGB: false))
        var raster = RasterContent(format: .rgba32f)
        for start in stride(from: 0, to: size.height, by: Tile.size) {
            try Task.checkCancellation()
            let height = min(Tile.size, size.height - start)
            let bounds = IntRect(x: 0, y: start, width: size.width, height: height)
            var output = [SIMD4<Float>](repeating: .zero, count: bounds.area)
            let samples = try samplesForRows(start..<(start + height))
            let packed = [Float](unsafeUninitializedCapacity: bounds.area * 3) { packed, count in
                for y in 0..<height {
                    for x in 0..<size.width {
                        let sample = samples(x, start + y)
                        let i = y * size.width + x
                        packed[3 * i] = Float(sample.x)
                        packed[3 * i + 1] = Float(sample.y)
                        packed[3 * i + 2] = Float(sample.z)
                        output[i].w = Float(sample.w)
                    }
                }
                count = packed.count
            }
            let color = try transform.convert(packed)
            let channels = transform.outputChannels
            for i in output.indices {
                let a = output[i].w
                let j = i * channels
                output[i] = channels == 1 ? SIMD4(SIMD3(repeating: color[j] * a), a)
                    : SIMD4(SIMD3(color[j], color[j + 1], color[j + 2]) * a, a)
            }
            output.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: bounds) }
        }
        var document = Document(size: size, workingProfile: destination, pixelFormat: .rgba32f,
                                layers: [Layer(name: "Background", content: .pixels(raster))])
        if destination.graySpace != nil { document.colorMode = .grayscale }
        return document
    }

    func decodedTIFF(_ image: CGImage, orientation: Int, photometric: Int) throws -> Document {
        let size = ImageTiles.orientedSize(width: image.width, height: image.height, orientation: orientation)
        try checkStorage(size)
        let bits = image.bitsPerComponent
        let sampleBytes = bits / 8
        let alpha = image.alphaInfo
        let hasAlpha = [CGImageAlphaInfo.first, .last, .premultipliedFirst, .premultipliedLast].contains(alpha)
        let associated = alpha == .premultipliedFirst || alpha == .premultipliedLast
        let colorStart = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(alpha) ? 1 : 0
        let fields = image.bitsPerPixel / max(bits, 1)
        guard image.colorSpace?.model == .lab, [8, 16].contains(bits), (3...4).contains(fields),
              colorStart + 2 < fields, !hasAlpha || fields == 4,
              let bytes = image.dataProvider?.data as Data?,
              image.bytesPerRow >= image.width * fields * sampleBytes,
              bytes.count / image.bytesPerRow >= image.height else {
            throw IOError.unsupportedFormat("this Lab TIFF sample layout")
        }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let little = order == .byteOrder16Little
        let encoding: LabEncoding = photometric == 8 ? .tiffCIELab : .tiffICCLab
        return try bytes.withUnsafeBytes { raw in
            try document(size: size) { x, y in
                let (sx, sy) = ImageTiles.sourcePoint(x: x, y: y, width: image.width, height: image.height,
                                                     orientation: orientation)
                let start = sy * image.bytesPerRow + sx * fields * sampleBytes
                func word(_ component: Int) -> UInt16 {
                    let offset = start + component * sampleBytes
                    if bits == 8 { return UInt16(raw[offset]) }
                    let v = raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                    return little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                }
                var codes = SIMD3(word(colorStart), word(colorStart + 1), word(colorStart + 2))
                // ImageIO biases TIFF CIELAB chroma before exposing the provider data.
                if photometric == 8 {
                    let bias: UInt16 = bits == 8 ? 0x80 : 0x8000
                    codes.y ^= bias
                    codes.z ^= bias
                }
                let lab = bits == 8 ? encoding.decode(SIMD3<UInt8>(truncatingIfNeeded: codes)) : encoding.decode(codes)
                let a = hasAlpha ? Double(word(colorStart == 1 ? 0 : 3)) / Double(bits == 8 ? 255 : 65535) : 1
                return SIMD4(associated && a > 0 ? lab / a : lab, a)
            }
        }
    }
}
