// Layer and mask thumbnails, rendered off the main thread and cached by what they show (the view is
// `ThumbnailView` in `LayersListControls.swift`).
import ChromaCore
import ChromaRender
import CoreGraphics

/// Thumbnail geometry shared by the row models and the AppKit thumbnail view.
enum LayerThumbnail {
    /// Thumbnail pixels per side (32 pt at 2×).
    static let pixelSide = 64
}

/// Renders thumbnails on a utility-priority task; cancelling the caller cancels the work.
enum ThumbnailRenderer {
    static func render(layer: Layer, key: ThumbnailKey, colorSpace: CGColorSpace) async -> CGImage? {
        let work = Task.detached(priority: .utility) { () -> CGImage? in
            let signposter = PerfSignpost.panels
            let state = signposter.beginInterval("thumbnail", id: signposter.makeSignpostID())
            defer { signposter.endInterval("thumbnail", state) }
            if key.isVectorMask {
                return layer.vectorMask.flatMap { ImageSampling.thumbnail(of: $0, canvas: key.canvas, maxSide: key.maxSide) }
            }
            if key.isMask, let m = layer.mask { return ImageSampling.thumbnail(of: m, canvas: key.canvas, maxSide: key.maxSide) }
            if let fill = key.gradientFill {
                return ImageSampling.thumbnail(of: fill, mode: key.colorMode ?? .rgb, canvas: key.canvas, maxSide: key.maxSide,
                                               colorSpace: colorSpace, profile: key.workingProfile)
            }
            if let fill = key.patternFill {
                return ImageSampling.thumbnail(of: fill, mode: key.colorMode ?? .rgb, canvas: key.canvas,
                                               maxSide: key.maxSide, colorSpace: colorSpace, profile: key.workingProfile)
            }
            if let r = layer.raster { return ImageSampling.thumbnail(of: r, canvas: key.canvas, maxSide: key.maxSide, colorSpace: colorSpace, profile: key.workingProfile) }
            if let raster = layer.inkRaster, let profile = key.inkProfile, !Task.isCancelled {
                var doc = Document(size: key.canvas, inkFormat: raster.format, profile: profile)
                doc.layers = [Layer(name: layer.name, content: .inks(raster))]
                let result = try? Compositor().displayPreview(doc, maxDimension: key.maxSide)
                return result?.pixels.makeCGImage(colorSpace: doc.presentationColorSpace)
            }
            return nil
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}

