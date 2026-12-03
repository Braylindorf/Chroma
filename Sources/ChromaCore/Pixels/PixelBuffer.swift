import CoreGraphics
import Foundation
import Synchronization
import simd

/// A contiguous RGBA image: half-float, premultiplied alpha, gamma-encoded in the document's
/// color space, row-major with the top row first. Layout is identical to `MTLPixelFormat.rgba16Float`
/// and to a CoreGraphics 16-bit float premultiplied-last little-endian bitmap, so it can be uploaded
/// to Metal or drawn into with CoreGraphics without conversion.
public struct PixelBuffer: Sendable, Equatable {
    public private(set) var width: Int
    public private(set) var height: Int
    /// `width * height * 4` components (r, g, b, a) premultiplied.
    public var data: [Float16] {
        get { deferredFill?.data() ?? components }
        set {
            deferredFill = nil
            components = newValue
        }
        _modify {
            if let fill = deferredFill {
                components = fill.data()
                deferredFill = nil
            }
            yield &components
        }
    }

    private var components: [Float16]
    private var deferredFill: PixelBufferFill?

    // Tile writers can consume a fill without ever allocating a whole canvas of it.
    var deferredFillPixel: SIMD4<Float16>? { deferredFill?.pixel }

    public static let bytesPerPixel = 8
    public var bytesPerRow: Int { width * Self.bytesPerPixel }
    public var size: IntSize { IntSize(width: width, height: height) }
    public var bounds: IntRect { IntRect(size: size) }

    /// Transparent buffer.
    public init(width: Int, height: Int) {
        precondition(width >= 0 && height >= 0)
        self.width = width
        self.height = height
        self.components = [Float16](repeating: 0, count: width * height * 4)
    }
    public init(size: IntSize) { self.init(width: size.width, height: size.height) }

    public init(width: Int, height: Int, fill color: RGBA) {
        self.width = width
        self.height = height
        let pixel = SIMD4<Float16>(color.premultiplied)
        let area = width * height
        if area >= Tile.size * Tile.size {
            components = []
            deferredFill = PixelBufferFill(pixel: pixel, count: area)
        } else {
            components = PixelBufferFill.makeData(pixel, count: area)
        }
    }

    public init(width: Int, height: Int, data: [Float16]) {
        precondition(data.count == width * height * 4, "PixelBuffer data size mismatch")
        self.width = width; self.height = height; self.components = data
    }

    @inline(__always) public func index(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }

    /// Premultiplied pixel. Out-of-bounds reads return transparent.
    @inline(__always) public func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard x >= 0, y >= 0, x < width, y < height else { return .zero }
        if let pixel = deferredFillPixel { return SIMD4<Float>(pixel) }
        let i = index(x, y)
        return SIMD4(Float(components[i]), Float(components[i + 1]), Float(components[i + 2]), Float(components[i + 3]))
    }
    /// Sets a premultiplied pixel. Out-of-bounds writes are ignored.
    @inline(__always) public mutating func setPixel(_ x: Int, _ y: Int, _ v: SIMD4<Float>) {
        guard x >= 0, y >= 0, x < width, y < height else { return }
        let i = index(x, y)
        if let fill = deferredFill {
            components = fill.data()
            deferredFill = nil
        }
        components[i] = Float16(v.x); components[i + 1] = Float16(v.y)
        components[i + 2] = Float16(v.z); components[i + 3] = Float16(v.w)
    }
    /// Straight-alpha color at a pixel.
    public func color(_ x: Int, _ y: Int) -> RGBA { RGBA(premultiplied: pixel(x, y)) }

    /// Copy of a sub-rectangle. Parts of `rect` outside the buffer are transparent.
    public func cropped(to rect: IntRect) -> PixelBuffer {
        var out = PixelBuffer(width: max(0, rect.width), height: max(0, rect.height))
        out.paste(self, at: IntPoint(x: -rect.x, y: -rect.y))
        return out
    }

    /// Replaces pixels with `src` placed so its top-left lands at `origin` (clipped).
    public mutating func paste(_ src: PixelBuffer, at origin: IntPoint) {
        let dstRect = IntRect(origin: origin, size: src.size).intersection(bounds)
        guard !dstRect.isEmpty else { return }
        let rowComponents = dstRect.width * 4
        let srcW = src.width, dstW = width
        src.data.withUnsafeBufferPointer { s in
            data.withUnsafeMutableBufferPointer { d in
                for y in dstRect.minY..<dstRect.maxY {
                    let sy = y - origin.y, sx = dstRect.minX - origin.x
                    let si = (sy * srcW + sx) * 4
                    let di = (y * dstW + dstRect.minX) * 4
                    d.baseAddress!.advanced(by: di).update(from: s.baseAddress!.advanced(by: si), count: rowComponents)
                }
            }
        }
    }

    /// Source-over composites `src` (premultiplied) onto this buffer at `origin` with an extra opacity.
    public mutating func composite(_ src: PixelBuffer, at origin: IntPoint, opacity: Float = 1) {
        let dstRect = IntRect(origin: origin, size: src.size).intersection(bounds)
        guard !dstRect.isEmpty else { return }
        for y in dstRect.minY..<dstRect.maxY {
            for x in dstRect.minX..<dstRect.maxX {
                let s = src.pixel(x - origin.x, y - origin.y) * opacity
                if s.w <= 0 { continue }
                let d = pixel(x, y)
                setPixel(x, y, s + d * (1 - s.w))
            }
        }
    }

    public mutating func fill(_ color: RGBA) {
        self = PixelBuffer(width: width, height: height, fill: color)
    }

    /// True when every pixel's alpha is zero.
    public var isFullyTransparent: Bool {
        if let pixel = deferredFillPixel { return pixel.w == 0 }
        return components.withUnsafeBufferPointer { p in
            var i = 3
            while i < p.count { if p[i] != 0 { return false }; i += 4 }
            return true
        }
    }

    /// Tight bounds of non-transparent pixels, or nil if empty.
    public func opaqueBounds() -> IntRect? {
        if let pixel = deferredFillPixel { return pixel.w == 0 ? nil : bounds }
        var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
        components.withUnsafeBufferPointer { p in
            for y in 0..<height {
                var row = (y * width) * 4 + 3
                for x in 0..<width {
                    if p[row] != 0 {
                        if x < x0 { x0 = x }; if x > x1 { x1 = x }
                        if y < y0 { y0 = y }; if y > y1 { y1 = y }
                    }
                    row += 4
                }
            }
        }
        return x1 < x0 ? nil : IntRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// Equality compares dimensions and the contiguous RGBA components.
    public static func == (lhs: PixelBuffer, rhs: PixelBuffer) -> Bool {
        lhs.size == rhs.size && lhs.data == rhs.data
    }
}

/// Copies share a deferred fill and its eventual contiguous storage. The public array
/// still uses ordinary value semantics when a caller mutates one copy.
final class PixelBufferFill: Sendable {
    let pixel: SIMD4<Float16>
    let count: Int
    private let cached = Mutex<[Float16]?>(nil)

    init(pixel: SIMD4<Float16>, count: Int) {
        self.pixel = pixel
        self.count = count
    }

    func data() -> [Float16] {
        cached.withLock { cache in
            if let cache { return cache }
            let result = Self.makeData(pixel, count: count)
            cache = result
            return result
        }
    }

    static func makeData(_ pixel: SIMD4<Float16>, count: Int) -> [Float16] {
        var data = [Float16]()
        data.reserveCapacity(count * 4)
        for _ in 0..<count {
            data.append(pixel.x)
            data.append(pixel.y)
            data.append(pixel.z)
            data.append(pixel.w)
        }
        return data
    }
}

// MARK: - CoreGraphics interop

public extension PixelBuffer {
    /// Bitmap info matching the buffer's memory layout.
    static let cgBitmapInfo: CGBitmapInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedLast.rawValue
        | CGBitmapInfo.floatComponents.rawValue
        | CGBitmapInfo.byteOrder16Little.rawValue)

    /// Decodes a CGImage, converting it into `colorSpace` (the document's working space).
    init?(cgImage: CGImage, colorSpace: CGColorSpace) {
        self.init(width: cgImage.width, height: cgImage.height)
        let ok: Bool = withCGContext(colorSpace: colorSpace, flipped: false) { ctx in
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            return true
        } ?? false
        if !ok { return nil }
    }

    /// Runs `body` with a CGContext drawing directly into this buffer's memory.
    /// With `flipped` (default) the CTM is y-down with the origin at the top-left, matching document space.
    /// Returns nil if CoreGraphics can't create the context.
    @discardableResult
    mutating func withCGContext<T>(colorSpace: CGColorSpace, flipped: Bool = true, _ body: (CGContext) throws -> T) rethrows -> T? {
        let w = width, h = height, bpr = bytesPerRow
        guard w > 0, h > 0 else { return nil }
        return try data.withUnsafeMutableBytes { raw -> T? in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16,
                                      bytesPerRow: bpr, space: colorSpace, bitmapInfo: Self.cgBitmapInfo.rawValue)
            else { return nil }
            if flipped {
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: 1, y: -1)
            }
            return try body(ctx)
        }
    }

    /// A CGImage sharing a copy of the pixels, tagged with `colorSpace`.
    func makeCGImage(colorSpace: CGColorSpace) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let bytes = data.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: Self.cgBitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Interleaved RGBA bytes, clamped to 0…255 and unpremultiplied by default.
    func rgba8(straight: Bool = true) -> [UInt8] {
        data.withUnsafeBytes { source in
            [UInt8](unsafeUninitializedCapacity: source.count / 2) { destination, initialized in
                let bytes = UnsafeMutableRawBufferPointer(destination)
                for offset in stride(from: 0, to: source.count, by: Self.bytesPerPixel) {
                    var rgba = simd_float(source.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float16>.self))
                    if straight && rgba.w > 0 {
                        let inv = 1 / rgba.w
                        rgba *= SIMD4(inv, inv, inv, 1)
                    }
                    rgba = simd_clamp(rgba, .zero, SIMD4(repeating: 1))
                    let pixel = simd_uchar(rgba * 255 + 0.5)
                    bytes.storeBytes(of: pixel, toByteOffset: offset / 2, as: SIMD4<UInt8>.self)
                }
                initialized = destination.count
            }
        }
    }
}
