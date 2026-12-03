import ChromaCore
import Foundation

extension DocumentIO {
    /// Uses the native lossless tile representation for the private clipboard image.
    package static func encodeFloat32Clipboard(_ raster: RasterContent, size: IntSize,
                                               profile: WorkingColorProfile) throws -> Data {
        let document = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f,
                                layers: [Layer(name: "Clipboard", content: .pixels(raster))])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try NativeDocument.write(document, to: url)
        return try Data(contentsOf: url)
    }

    /// Accepts the one-layer Float32 image written by Copy.
    package static func decodeFloat32Clipboard(_ data: Data) throws -> Document {
        let document = try NativeDocument.read(data)
        guard document.colorMode == .rgb, document.pixelFormat == .rgba32f,
              directWorkingRaster(document)?.surface.format == .rgba32f else {
            throw IOError.unsupportedFormat("this Float32 clipboard layout")
        }
        return document
    }
}
