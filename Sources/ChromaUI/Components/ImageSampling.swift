// Small images derived from document pixels (layer thumbnails, navigator, histogram), computed off the main
// thread and cached by tile versions / mask revisions.
import ChromaCore
import ChromaRender
import CoreGraphics
import Observation
import SwiftUI

/// Pure pixel sampling, safe to run on any thread.
nonisolated enum ImageSampling {
    /// Fits `size` into a `maxSide` square, keeping aspect (at least 1×1).
    static func fitted(_ size: IntSize, maxSide: Int) -> IntSize {
        let w = max(size.width, 1), h = max(size.height, 1)
        let s = Double(maxSide) / Double(max(w, h))
        return IntSize(width: max(1, Int((Double(w) * s).rounded())), height: max(1, Int((Double(h) * s).rounded())))
    }

    /// Canvas-sized thumbnail of a raster (2×2 supersampled point reads; cheap for sparse tiles).
    static func thumbnail(of raster: RasterContent, canvas: IntSize, maxSide: Int, colorSpace: CGColorSpace, profile: WorkingColorProfile? = nil) -> CGImage? {
        let t = fitted(canvas, maxSide: maxSide)
        var out = PixelBuffer(width: t.width, height: t.height)
        let sx = Double(canvas.width) / Double(t.width), sy = Double(canvas.height) / Double(t.height)
        guard let bounds = raster.surface.allocatedBounds?.offset(by: raster.offset) else { return out.makeCGImage(colorSpace: colorSpace) }
        for y in 0..<t.height {
            if Task.isCancelled { return nil }
            for x in 0..<t.width {
                var acc = SIMD4<Float>(repeating: 0)
                for (ox, oy) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                    let p = IntPoint(x: Int((Double(x) + ox) * sx), y: Int((Double(y) + oy) * sy))
                    if bounds.contains(p) { acc += raster.pixel(atDocument: p) }
                }
                out.setPixel(x, y, acc * 0.25)
            }
        }
        if let profile, !profile.usesTaggedPresentation { return try? MetalContext.shared.thumbnailImage(out, profile: profile) }
        return out.makeCGImage(colorSpace: colorSpace)
    }

    /// Canvas-sized grayscale thumbnail of a layer mask.
    static func thumbnail(of mask: LayerMask, canvas: IntSize, maxSide: Int) -> CGImage? {
        let t = fitted(canvas, maxSide: maxSide)
        var bytes = [UInt8](repeating: 0, count: t.width * t.height)
        let sx = Double(canvas.width) / Double(t.width), sy = Double(canvas.height) / Double(t.height)
        for y in 0..<t.height {
            if Task.isCancelled { return nil }
            for x in 0..<t.width {
            bytes[y * t.width + x] = mask.value(atDocument: IntPoint(x: Int((Double(x) + 0.5) * sx), y: Int((Double(y) + 0.5) * sy)))
        } }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: t.width, height: t.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: t.width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Grayscale image of an 8-bit mask (white = 255).
    static func grayImage(_ g: GrayBuffer) -> CGImage? {
        guard g.width > 0, g.height > 0, let provider = CGDataProvider(data: Data(g.data) as CFData) else { return nil }
        return CGImage(width: g.width, height: g.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: g.width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Layer thumbnail cache

struct ThumbnailKey: Hashable, Sendable {
    var layer: LayerID
    var isMask: Bool
    var version: UInt64
    var tileCount: Int
    var offset: IntPoint
    var canvas: IntSize
    var maxSide: Int
    var inkProfile: CMYKProfile? = nil
    var workingProfile: WorkingColorProfile? = nil
}

/// Process-wide cache of layer and mask thumbnails.
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private var images: [ThumbnailKey: CGImage] = [:]
    private var order: [ThumbnailKey] = []
    private let limit = 400

    func image(_ key: ThumbnailKey) -> CGImage? { images[key] }
    func store(_ img: CGImage, for key: ThumbnailKey) {
        if images[key] == nil { order.append(key) }
        images[key] = img
        if order.count > limit {
            for k in order.prefix(order.count - limit) { images[k] = nil }
            order.removeFirst(order.count - limit)
        }
    }
}

// MARK: - Composite sampler (navigator, histogram, info, levels/curves backdrops)

/// A downsampled composite of one document plus its histogram, refreshed (debounced) when pixels change.
@Observable
@MainActor
final class CompositeSampler {
    static func `for`(_ session: EditorSession) -> CompositeSampler { session.compositeSampler }

    private(set) var image: CGImage?
    private(set) var preview: PixelBuffer?
    private(set) var histogram: Histogram?
    /// Size of the document the preview was made from.
    private(set) var documentSize: IntSize = .zero
    @ObservationIgnored private var revision: CompositeRevision?
    @ObservationIgnored private var requestedRevision: CompositeRevision?
    @ObservationIgnored private var task: Task<Void, Never>?

    nonisolated static let previewSide = 512

    /// Schedules a refresh for the session's current pixels. Cheap to call repeatedly.
    func refresh(_ session: EditorSession, debounce: Duration = .milliseconds(200)) {
        let rev = CompositeRevision(session)
        guard rev != revision, rev != requestedRevision else { return }
        task?.cancel()
        requestedRevision = rev
        task = Task { [weak self, weak session] in
            if self?.image != nil { try? await Task.sleep(for: debounce) }
            guard !Task.isCancelled, let self, let session else { return }
            let document = session.document
            let size = document.size
            let compositor = session.compositor
            let previewTask = Task.detached(priority: .utility) {
                let (small, display, histogram) = try compositor.panelPreview(document, maxDimension: CompositeSampler.previewSide)
                try Task.checkCancellation()
                return (small, histogram, display.makeCGImage(colorSpace: document.presentationColorSpace))
            }
            let result = try? await withTaskCancellationHandler {
                try await previewTask.value
            } onCancel: {
                previewTask.cancel()
            }
            guard !Task.isCancelled else { return }
            self.requestedRevision = nil
            guard let result else { return }
            self.preview = result.0
            self.histogram = result.1
            self.image = result.2
            self.documentSize = size
            self.revision = rev
        }
    }

    func color(at point: IntPoint, revision: CompositeRevision) -> RGBA? {
        guard let preview, self.revision == revision, IntRect(size: documentSize).contains(point) else { return nil }
        return preview.color(point.x * preview.width / documentSize.width, point.y * preview.height / documentSize.height)
    }
}

struct CompositeRevision: Equatable {
    let session: UUID
    let pixels: Int
    let structure: Int

    init(_ session: EditorSession) {
        self.session = session.id
        pixels = session.pixelRevision
        structure = session.structureRevision
    }
}

/// Fixed colors for channel data (histogram/curves/levels). Data colors, not chrome; same in both themes.
enum ChannelPalette {
    static let red = Color(.sRGB, red: 0.92, green: 0.26, blue: 0.24)
    static let green = Color(.sRGB, red: 0.20, green: 0.72, blue: 0.33)
    static let blue = Color(.sRGB, red: 0.22, green: 0.47, blue: 0.95)
}

