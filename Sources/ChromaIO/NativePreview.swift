import ChromaCore
import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCore

enum NativePreview {
    static func png(_ document: Document, serial: Bool = false, flattened: PixelBuffer?, workingPreview: PixelBuffer? = nil) throws -> Data {
        let maximumSide = 256.0
        let scale = min(1, maximumSide / Double(max(document.size.width, document.size.height)))
        let width = max(1, Int((Double(document.size.width) * scale).rounded()))
        let height = max(1, Int((Double(document.size.height) * scale).rounded()))
        let profile = WorkingColorProfile.displayP3
        if document.colorMode == .cmyk, let profile = document.cmykProfile {
            let transform = try InkColorTransform(source: profile.appleProfile, destination: WorkingColorProfile.displayP3.apple)
            var preview = PixelBuffer(width: width, height: height)
            for y in 0..<height {
                let sourceY = (2*y+1)*document.size.height/(2*height)
                let samples = width == document.size.width
                    ? document.mergedInkRow(at: IntPoint(x: 0, y: sourceY), width: width)
                    : (0..<width).map { x in
                        document.mergedInks(at: IntPoint(x: (2*x+1)*document.size.width/(2*width), y: sourceY))
                    }
                let inks = samples.flatMap { s in [s.straight.x, s.straight.y, s.straight.z, s.straight.w] }
                let rgb = try transform.convert(inks)
                for x in 0..<width {
                    let a = samples[x].alpha
                    preview.setPixel(x, y, SIMD4(rgb[3*x]*a, rgb[3*x+1]*a, rgb[3*x+2]*a, a))
                }
            }
            return try RasterIO.encode(preview, profile: .displayP3, resolution: nil, format: .png, options: .init())
        }

        let rows: [[SIMD4<Float>]]
        if let workingPreview {
            rows = (0..<height).map { y in (0..<width).map { workingPreview.pixel($0, y) } }
        } else if let flattened, flattened.size == document.size {
            let space = document.pixelFormat == .rgba32f ? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) : document.colorSpace
            guard let space else { throw IOError.writeFailed("could not create an extended preview resampling space") }
            let buffer = try downsample(flattened, width: width, height: height, colorSpace: space)
            rows = (0..<height).map { y in (0..<width).map { buffer.pixel($0, y) } }
        } else {
            let composite = CPUComposite(document)
            let row: @Sendable (Int) -> [SIMD4<Float>] = { y in
                let sourceY = (2*y+1)*document.size.height/(2*height)
                return (0..<width).map { x in
                    let sourceX = (2*x+1)*document.size.width/(2*width)
                    return composite.pixel(at: IntPoint(x: sourceX, y: sourceY))
                }
            }
            // Deep stacks must stay on the reserved stack for per-pixel group blending too.
            rows = serial ? (0..<height).map(row) : ParallelIO.collect(count: height, row)
        }
        let conversion = try ColorConversion.make(from: document.colorProfile.apple, to: profile.apple,
                                                  options: InkConversionSettings().options(separatingRGB: false))
        let channels = conversion.inputChannels
        let straight = [Float](unsafeUninitializedCapacity: width * height * channels) { packed, count in
            for y in 0..<height {
                for x in 0..<width {
                    let color = RGBA(premultiplied: rows[y][x])
                    let i = (y * width + x) * channels
                    packed[i] = color.r
                    if channels == 3 {
                        packed[i + 1] = color.g
                        packed[i + 2] = color.b
                    }
                }
            }
            count = packed.count
        }
        let encoded: [Float]
        if document.pixelFormat == .rgba32f, case .owned = conversion.route {
            encoded = try [Float](unsafeUninitializedCapacity: width * height * 3) { output, count in
                for i in 0..<(width * height) {
                    let j = i * channels
                    let sample = channels == 1 ? SIMD4<Double>(Double(straight[j]), 0, 0, 0)
                        : SIMD4<Double>(Double(straight[j]), Double(straight[j + 1]), Double(straight[j + 2]), 0)
                    let linear = try conversion.linearDisplayP3(sample)
                    for c in 0..<3 {
                        output[3 * i + c] = Float(TransferFunction.sRGB.encode(clamp(linear[c], 0, 1)))
                    }
                }
                count = output.count
            }
        } else {
            encoded = try conversion.convert(straight)
        }
        var clipped = PixelBuffer(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                let a = rows[y][x].w
                // The PNG is SDR. Clip straight display codes only after conversion to Display P3.
                clipped.setPixel(x, y, SIMD4(clamp(encoded[i], 0, 1) * a, clamp(encoded[i + 1], 0, 1) * a,
                                             clamp(encoded[i + 2], 0, 1) * a, a))
            }
        }
        return try RasterIO.encode(clipped, profile: profile, resolution: nil, format: .png, options: .init())
    }

    private static func downsample(_ pixels: PixelBuffer, width: Int, height: Int, colorSpace: CGColorSpace) throws -> PixelBuffer {
        if pixels.width == width, pixels.height == height { return pixels }
        var preview = PixelBuffer(width: width, height: height)
        let ok = pixels.data.withUnsafeBytes { source -> Bool in
            // The provider and bitmap draw stay within the lifetime of the borrowed pixels.
            guard let provider = CGDataProvider(dataInfo: nil, data: source.baseAddress!, size: source.count,
                                               releaseData: { _, _, _ in }),
                  let image = CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 16, bitsPerPixel: 64,
                                      bytesPerRow: pixels.bytesPerRow, space: colorSpace, bitmapInfo: PixelBuffer.cgBitmapInfo,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return false }
            return preview.withCGContext(colorSpace: colorSpace, flipped: false) {
                $0.interpolationQuality = .high
                $0.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            } ?? false
        }
        guard ok else { throw IOError.writeFailed("could not resample the Chroma preview") }
        return preview
    }
}
