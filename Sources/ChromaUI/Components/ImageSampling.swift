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
        return image(out, colorSpace: colorSpace, profile: profile)
    }

    /// Canvas-sized thumbnail of a gradient fill without its masks. Drawn from the settings at this size, so the canvas
    /// size costs nothing.
    static func thumbnail(of fill: GradientFill, mode: ColorMode, canvas: IntSize, maxSide: Int, colorSpace: CGColorSpace, profile: WorkingColorProfile?) -> CGImage? {
        let t = fitted(canvas, maxSide: maxSide)
        var out = PixelBuffer(width: t.width, height: t.height)
        let sampler = fill.sampler(in: IntRect(size: t), for: Layer(name: "", content: .gradientFill(fill)))
        for y in 0..<t.height {
            if Task.isCancelled { return nil }
            for x in 0..<t.width {
                out.setPixel(x, y, mode.constrained(sampler.color(at: IntPoint(x: x, y: y)), in: colorSpace).premultiplied)
            }
        }
        return image(out, colorSpace: colorSpace, profile: profile)
    }

    static func thumbnail(of fill: PatternFill, mode: ColorMode, canvas: IntSize, maxSide: Int,
                          colorSpace: CGColorSpace, profile: WorkingColorProfile?) -> CGImage? {
        guard fill.isValid, !canvas.isEmpty else { return nil }
        let size = fitted(canvas, maxSide: maxSide)
        let step = SIMD2(Double(canvas.width) / Double(size.width), Double(canvas.height) / Double(size.height))
        guard !Task.isCancelled else { return nil }
        let sampler = fill.sampler(footprint: max(1, Int(max(step.x, step.y).rounded())))
        guard !Task.isCancelled else { return nil }
        let samples = sampler.thumbnailSamples(size: size, step: step)
        var output = PixelBuffer(width: size.width, height: size.height)
        for y in 0..<size.height {
            if Task.isCancelled { return nil }
            for x in 0..<size.width {
                let pixel = samples[y * size.width + x]
                if mode == .bitmap || mode == .grayscale {
                    output.setPixel(x, y, mode.constrained(RGBA(premultiplied: pixel), in: colorSpace).premultiplied)
                } else {
                    output.setPixel(x, y, pixel)
                }
            }
        }
        return image(output, colorSpace: colorSpace, profile: profile)
    }

    /// `pixels` as the canvas presents them.
    private static func image(_ pixels: PixelBuffer, colorSpace: CGColorSpace, profile: WorkingColorProfile?) -> CGImage? {
        if let profile, !profile.usesTaggedPresentation { return try? MetalContext.shared.thumbnailImage(pixels, profile: profile) }
        return pixels.makeCGImage(colorSpace: colorSpace)
    }

    /// Canvas-sized grayscale thumbnail of a layer mask.
    static func thumbnail(of mask: LayerMask, canvas: IntSize, maxSide: Int) -> CGImage? {
        if mask.adjustments != .standard {
            return maskThumbnail(LayerCoverage(pixel: mask, vector: nil), canvas: canvas, maxSide: maxSide)
        }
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

    /// Canvas-sized thumbnail of a vector mask: white inside the outline, gray outside. Drawn from the outline at this
    /// size, so the canvas size costs nothing.
    static func thumbnail(of mask: VectorMask, canvas: IntSize, maxSide: Int) -> CGImage? {
        if mask.adjustments != .standard, !mask.revealsAllWhenEmpty {
            return maskThumbnail(LayerCoverage(pixel: nil, vector: mask), canvas: canvas, maxSide: maxSide, grayOutside: true)
        }
        let t = fitted(canvas, maxSide: maxSide)
        guard let ctx = CGContext(data: nil, width: t.width, height: t.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: t.width, height: t.height)
        let inside: CGFloat = mask.isInverted ? 0.5 : 1
        ctx.setFillColor(gray: mask.revealsAllWhenEmpty ? 1 : 1.5 - inside, alpha: 1)
        ctx.fill(bounds)
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: bounds.width / CGFloat(max(canvas.width, 1)), y: -bounds.height / CGFloat(max(canvas.height, 1)))
        ctx.concatenate(mask.transform)
        ctx.setFillColor(gray: inside, alpha: 1)
        ctx.addPath(mask.drawing)
        ctx.fillPath()
        return ctx.makeImage()
    }

    private static func maskThumbnail(_ coverage: LayerCoverage, canvas: IntSize, maxSide: Int,
                                      grayOutside: Bool = false) -> CGImage? {
        let size = fitted(canvas, maxSide: maxSide)
        guard !size.isEmpty else { return nil }
        let sx = Double(canvas.width) / Double(size.width), sy = Double(canvas.height) / Double(size.height)
        var buffer = GrayBuffer(size: size)
        for y in 0..<size.height {
            if Task.isCancelled { return nil }
            for x in 0..<size.width {
                let point = IntPoint(x: Int((Double(x) + 0.5) * sx), y: Int((Double(y) + 0.5) * sy))
                let value = coverage.thumbnailValue(at: point)
                buffer[x, y] = UInt8(clamp(((grayOutside ? 0.5 + value * 0.5 : value) * 255).rounded(), 0, 255))
            }
        }
        return grayImage(buffer)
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
    var isVectorMask = false
    var gradientFill: GradientFill? = nil
    var patternFill: PatternFill? = nil
    /// The mode a gradient fill is drawn in: a Bitmap shows black and white.
    var colorMode: ColorMode? = nil
}

extension ThumbnailKey {
    init?(patternFillOf layer: Layer, in document: ChromaCore.Document) {
        guard case .patternFill(let fill) = layer.content else { return nil }
        self.init(layer: layer.id, isMask: false, version: 0, tileCount: 0, offset: .zero, canvas: document.size,
                  maxSide: LayerThumbnail.pixelSide, workingProfile: document.colorProfile, patternFill: fill,
                  colorMode: document.colorMode)
    }

    /// A gradient fill has no pixels or version of its own: its settings are the key.
    init?(gradientFillOf layer: Layer, in document: ChromaCore.Document) {
        guard case .gradientFill(let fill) = layer.content else { return nil }
        self.init(layer: layer.id, isMask: false, version: 0, tileCount: 0, offset: .zero, canvas: document.size,
                  maxSide: LayerThumbnail.pixelSide, workingProfile: document.colorProfile, gradientFill: fill, colorMode: document.colorMode)
    }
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
    /// Why the last read failed. Cleared when the next one starts.
    private(set) var problem: String?
    @ObservationIgnored private var revision: CompositeRevision?
    @ObservationIgnored private var requestedRevision: CompositeRevision?
    @ObservationIgnored private var task: Task<Void, Never>?

    nonisolated static let previewSide = 512

    typealias Reading = (preview: PixelBuffer, histogram: Histogram, image: CGImage?)
    typealias Read = @Sendable (ChromaCore.Document) throws -> Reading

    /// Schedules a refresh for the session's current pixels. Cheap to call repeatedly. Returns the read it started.
    @discardableResult
    func refresh(_ session: EditorSession, debounce: Duration = .milliseconds(200),
                 read: Read? = nil) -> Task<Void, Never>? {
        let rev = CompositeRevision(session)
        guard rev != revision, rev != requestedRevision else { return nil }
        task?.cancel()
        requestedRevision = rev
        if problem != nil { problem = nil }
        let work = Task { [weak self, weak session] in
            if self?.image != nil { try? await Task.sleep(for: debounce) }
            guard !Task.isCancelled, let self, let session else { return }
            let document = session.document
            let compositor = session.compositor
            let previewTask = Task.detached(priority: .utility) { () throws -> Reading in
                if let read { return try read(document) }
                let (small, display, histogram) = try compositor.panelPreview(document, maxDimension: CompositeSampler.previewSide)
                try Task.checkCancellation()
                return (small, histogram, display.makeCGImage(colorSpace: document.presentationColorSpace))
            }
            let result = await withTaskCancellationHandler {
                await previewTask.result
            } onCancel: {
                previewTask.cancel()
            }
            guard !Task.isCancelled else { return }
            self.requestedRevision = nil
            switch result {
            case .success(let reading):
                self.preview = reading.preview
                self.histogram = reading.histogram
                self.image = reading.image
                self.revision = rev
            case .failure(let error):
                self.problem = "Couldn’t sample the composite: \(error)"
            }
        }
        task = work
        return work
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

