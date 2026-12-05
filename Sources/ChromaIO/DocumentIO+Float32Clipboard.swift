import ChromaCore
import Foundation

extension DocumentIO {
    /// Uses the native lossless tile representation for the private clipboard image.
    package static func encodeFloat32Clipboard(_ raster: RasterContent, size: IntSize,
                                               profile: WorkingColorProfile, mode: ColorMode = .rgb) throws -> Data {
        var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f,
                                layers: [Layer(name: "Clipboard", content: .pixels(raster))])
        // Other RGB-backed modes publish their rendered samples in the RGB carrier.
        if mode == .grayscale { document.colorMode = .grayscale }
        return try NativeDocument.encodeClipboardImage(document)
    }

    /// Accepts the one-layer Float32 image written by Copy, including images with a native preview.
    package static func decodeFloat32Clipboard(_ data: Data) throws -> Document {
        let document = try NativeDocument.read(data.startIndex == 0 ? data : Data(data), clipboardImage: true)
        guard let raster = document.layers.first?.raster else {
            throw IOError.unsupportedFormat("this Float32 clipboard layout")
        }
        let gray = document.colorMode == .grayscale
        for (coord, tile) in raster.surface.tiles {
            try Task.checkCancellation()
            let rect = TiledSurface.tileRect(coord)
            let valid = tile.withUnsafeBytes { bytes in
                let pixels = bytes.bindMemory(to: SIMD4<Float>.self)
                let entirelyInBounds = document.bounds.contains(rect)
                for (i, pixel) in pixels.enumerated() {
                    guard pixel.x.isFinite, pixel.y.isFinite, pixel.z.isFinite,
                          (0...1).contains(pixel.w),
                          !gray || (pixel.x == pixel.y && pixel.x == pixel.z) else { return false }
                    if !entirelyInBounds, pixel != .zero,
                       !document.bounds.contains(IntPoint(x: rect.x + i % Tile.size, y: rect.y + i / Tile.size)) {
                        return false
                    }
                }
                return true
            }
            guard valid else { throw IOError.corrupt("invalid Float32 clipboard samples") }
        }
        return document
    }
}
