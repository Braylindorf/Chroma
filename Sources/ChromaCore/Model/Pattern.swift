import CoreGraphics
import Foundation
import simd

/// A tileable raster pattern used by pattern fills and the Patterns panel.
///
/// Pixels are stored as row-major, top-to-bottom straight-alpha RGBA8 bytes (`width * height * 4`)
/// with an optional little-endian UInt16 or associated Float32 plane. The byte plane remains readable
/// by older preset stores and supplies thumbnails and legacy paint.
public struct Pattern: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var width: Int
    public var height: Int
    /// Straight-alpha RGBA8 bytes (`width * height * 4`).
    public var rgba8: Data
    /// Straight-alpha RGBA16 words in little-endian order, when captured from an exact raster.
    public private(set) var rgba16: Data?
    /// Associated RGBA Float32 in little-endian order, when captured from a 32-bit RGB document.
    package private(set) var rgba32f: Data?

    public var size: IntSize { IntSize(width: width, height: height) }
    public var isEmpty: Bool {
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        return width <= 0 || height <= 0 || overflow || rgba8.count % 4 != 0 || rgba8.count / 4 != count
    }

    private var exactData: Data? {
        guard let rgba16, rgba16.count % 2 == 0, rgba16.count / 2 == rgba8.count else { return nil }
        return rgba16
    }

    package init(name: String, size: IntSize, words: [SIMD4<UInt16>]) {
        width = size.width
        height = size.height
        id = UUID()
        self.name = name
        var bytes = Data(count: words.count * 4)
        words.withUnsafeBufferPointer { source in
            bytes.withUnsafeMutableBytes { raw in
                let target = raw.bindMemory(to: SIMD4<UInt8>.self)
                for i in source.indices {
                    let pixel = SIMD4<UInt32>(clamping: source[i])
                    target[i] = SIMD4<UInt8>(truncatingIfNeeded: (pixel &+ 128) / 257)
                }
            }
        }
        rgba8 = bytes
        rgba16 = words.withUnsafeBytes { Data($0) } // Apple silicon stores words little-endian.
    }


    package init(name: String, size: IntSize, floatPixels: [SIMD4<Float>]) {
        self.init(name: name, width: size.width, height: size.height, rgba8: floatPixels.map {
            PixelConversion.packRGBA8($0)
        }.withUnsafeBytes { Data($0) })
        rgba32f = floatPixels.withUnsafeBytes { Data($0) }
    }

    public init(id: UUID = UUID(), name: String, width: Int, height: Int, rgba8: Data) {
        self.id = id
        self.name = name
        self.width = max(0, width)
        self.height = max(0, height)
        self.rgba8 = rgba8
    }

    /// Creates a pattern by encoding a premultiplied working `PixelBuffer` into straight-alpha RGBA8.
    public init(id: UUID = UUID(), name: String, buffer: PixelBuffer) {
        self.id = id
        self.name = name
        self.width = buffer.width
        self.height = buffer.height
        self.rgba8 = Data(buffer.rgba8(straight: true))
    }

    /// Straight-alpha color at `(x, y)` wrapped seamlessly into `0..<width` × `0..<height`.
    @inline(__always)
    public func color(atX x: Int, y: Int) -> RGBA {
        guard !isEmpty else { return .clear }
        let px = Self.wrap(x, width)
        let py = Self.wrap(y, height)
        let i = (py * width + px) * 4
        return RGBA(
            r: Float(rgba8[i]) / 255,
            g: Float(rgba8[i + 1]) / 255,
            b: Float(rgba8[i + 2]) / 255,
            a: Float(rgba8[i + 3]) / 255
        )
    }

    /// Premultiplied pixel at `(x, y)` wrapped seamlessly into `0..<width` × `0..<height`.
    @inline(__always)
    public func premultipliedPixel(atX x: Int, y: Int) -> SIMD4<Float> {
        color(atX: x, y: y).premultiplied
    }

    package func exactPremultipliedPixel(atX x: Int, y: Int) -> SIMD4<Float> {
        guard !isEmpty, let data = exactData else { return premultipliedPixel(atX: x, y: y) }
        let i = Self.wrap(y, height) * width + Self.wrap(x, width)
        return data.withUnsafeBytes { raw in
            PixelConversion.unpackRGBA16(raw.loadUnaligned(fromByteOffset: i * 8, as: SIMD4<UInt16>.self))
        }
    }

    package func floatPremultipliedPixel(atX x: Int, y: Int) -> SIMD4<Float> {
        guard !isEmpty, let data = rgba32f, data.count % 16 == 0, data.count / 4 == rgba8.count else {
            return exactPremultipliedPixel(atX: x, y: y)
        }
        let i = Self.wrap(y, height) * width + Self.wrap(x, width)
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 16, as: SIMD4<Float>.self) }
    }

    /// Flat row-major premultiplied lookup table (`width * height`) for hot tiling loops.
    public func premultipliedTable() -> [SIMD4<Float>] {
        guard !isEmpty else { return [] }
        let count = width * height
        return rgba8.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return [SIMD4<Float>](unsafeUninitializedCapacity: count) { out, initialized in
                for p in 0..<count {
                    let i = p * 4
                    let a = Float(bytes[i + 3]) * (1 / 255)
                    let scale = a * (1 / 255)
                    out[p] = SIMD4(Float(bytes[i]) * scale, Float(bytes[i + 1]) * scale, Float(bytes[i + 2]) * scale, a)
                }
                initialized = count
            }
        }
    }

    /// Converts the pattern tile into a premultiplied Float16 `PixelBuffer`.
    public func toPixelBuffer() -> PixelBuffer {
        guard !isEmpty else { return PixelBuffer(size: .zero) }
        var out = PixelBuffer(width: width, height: height)
        let table = premultipliedTable()
        out.data.withUnsafeMutableBufferPointer { dst in
            for p in 0..<table.count {
                let c = table[p]
                let i = p * 4
                dst[i] = Float16(c.x)
                dst[i + 1] = Float16(c.y)
                dst[i + 2] = Float16(c.z)
                dst[i + 3] = Float16(c.w)
            }
        }
        return out
    }

    /// Creates a display CGImage for thumbnails and UI previews.
    public func makeCGImage(colorSpace: CGColorSpace = ColorProfile.sRGB.cgColorSpace) -> CGImage? {
        guard !isEmpty else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let provider = CGDataProvider(data: rgba8 as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace, bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    @inline(__always)
    public static func wrap(_ value: Int, _ period: Int) -> Int {
        let r = value % period
        return r < 0 ? r + period : r
    }
}

// MARK: - Procedural built-in presets

public extension Pattern {
    /// Seamless procedural patterns bundled with Chroma. Deterministic IDs let "Restore Defaults" avoid duplicates.
    static let builtInPresets: [Pattern] = [
        makeCheckerboard(),
        makeDiagonalStripes(),
        makePolkaDots(),
        makeGrid(),
        makeBlueprintGrid(),
        makeCrosshatch(),
        makeHerringbone(),
        makeHoneycomb(),
        makeLinenWeave(),
        makeHalftone(),
        makeBrick(),
        makeFineNoise(),
    ]

    private static func presetID(_ n: UInt8) -> UUID {
        UUID(uuid: (0x43, 0x48, 0x52, 0x4D, 0x50, 0x41, 0x54, 0x54, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, n))
    }

    private static func build(id: UInt8, name: String, width: Int, height: Int,
                              pixel: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8, UInt8)) -> Pattern {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                let i = (y * width + x) * 4
                bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = a
            }
        }
        return Pattern(id: presetID(id), name: name, width: width, height: height, rgba8: Data(bytes))
    }

    private static func blendByte(_ a: UInt8, _ b: UInt8, t: Float) -> UInt8 {
        let u = clamp(t, 0, 1)
        return UInt8(clamp((Float(a) * (1 - u) + Float(b) * u).rounded(), 0, 255))
    }

    private static func makeCheckerboard() -> Pattern {
        build(id: 1, name: "Checkerboard", width: 16, height: 16) { x, y in
            let dark = ((x / 8) + (y / 8)) % 2 == 1
            let v: UInt8 = dark ? 196 : 244
            return (v, v, v, 255)
        }
    }

    private static func makeDiagonalStripes() -> Pattern {
        build(id: 2, name: "Diagonal Stripes", width: 16, height: 16) { x, y in
            let d = (x + y) % 16
            let on = d < 6
            return on ? (56, 62, 72, 255) : (238, 240, 244, 255)
        }
    }

    private static func makePolkaDots() -> Pattern {
        let w = 24, h = 24
        let centers: [(Float, Float)] = [(6, 6), (18, 18)]
        let radius: Float = 3.6
        return build(id: 3, name: "Polka Dots", width: w, height: h) { x, y in
            var best: Float = 999
            for (cx, cy) in centers {
                for ox in [-Float(w), 0, Float(w)] {
                    for oy in [-Float(h), 0, Float(h)] {
                        let dx = Float(x) + 0.5 - (cx + ox)
                        let dy = Float(y) + 0.5 - (cy + oy)
                        best = min(best, (dx * dx + dy * dy).squareRoot())
                    }
                }
            }
            let cov = clamp(radius + 0.5 - best, 0, 1)
            return (blendByte(245, 58, t: cov), blendByte(243, 108, t: cov), blendByte(238, 198, t: cov), 255)
        }
    }

    private static func makeGrid() -> Pattern {
        build(id: 4, name: "Grid", width: 16, height: 16) { x, y in
            let line = x == 0 || y == 0
            return line ? (176, 180, 186, 255) : (248, 248, 248, 255)
        }
    }

    private static func makeBlueprintGrid() -> Pattern {
        build(id: 5, name: "Blueprint", width: 32, height: 32) { x, y in
            if x == 0 || y == 0 { return (112, 168, 224, 255) }
            if x % 8 == 0 || y % 8 == 0 { return (54, 104, 162, 255) }
            return (34, 78, 134, 255)
        }
    }

    private static func makeCrosshatch() -> Pattern {
        build(id: 6, name: "Crosshatch", width: 16, height: 16) { x, y in
            let a = (x + y) % 8 == 0
            let b = ((x - y) % 8 + 8) % 8 == 0
            if a && b { return (96, 94, 90, 255) }
            if a || b { return (156, 152, 146, 255) }
            return (242, 239, 233, 255)
        }
    }

    private static func makeHerringbone() -> Pattern {
        build(id: 7, name: "Herringbone", width: 32, height: 32) { x, y in
            let col = x / 8
            let lx = x % 8
            let shift = (col % 2 == 0) ? lx : (7 - lx)
            let ly = (y + shift) % 16
            let border = lx == 0 || ly == 0
            if border { return (118, 112, 104, 255) }
            let shade: UInt8 = (col % 2 == 0) ? 218 : 196
            return (shade, shade - 6, shade - 14, 255)
        }
    }

    private static func makeHoneycomb() -> Pattern {
        let w = 24, h = 28
        return build(id: 8, name: "Honeycomb", width: w, height: h) { x, y in
            let fx = Float(x) + 0.5, fy = Float(y) + 0.5
            let cells: [(Float, Float)] = [(6, 7), (18, 21)]
            var d1: Float = 999, d2: Float = 999
            for (cx, cy) in cells {
                for ox in [-Float(w), 0, Float(w)] {
                    for oy in [-Float(h), 0, Float(h)] {
                        let dx = fx - (cx + ox), dy = fy - (cy + oy)
                        let d = (dx * dx + dy * dy).squareRoot()
                        if d < d1 { d2 = d1; d1 = d } else if d < d2 { d2 = d }
                    }
                }
            }
            let edge = clamp(1.3 - (d2 - d1), 0, 1)
            return (blendByte(244, 186, t: edge), blendByte(218, 134, t: edge), blendByte(142, 42, t: edge), 255)
        }
    }

    private static func makeLinenWeave() -> Pattern {
        build(id: 9, name: "Linen Weave", width: 16, height: 16) { x, y in
            let over = ((x / 4) + (y / 4)) % 2 == 0
            let thread = over ? (y % 4) : (x % 4)
            let base: Int = over ? 222 : 206
            let delta = (thread == 0 || thread == 3) ? -12 : 6
            let r = UInt8(clamp(base + delta, 0, 255))
            let g = UInt8(clamp(base + delta - 6, 0, 255))
            let b = UInt8(clamp(base + delta - 16, 0, 255))
            return (r, g, b, 255)
        }
    }

    private static func makeHalftone() -> Pattern {
        let w = 16, h = 16
        let centers: [(Float, Float)] = [(4, 4), (12, 12)]
        return build(id: 10, name: "Halftone", width: w, height: h) { x, y in
            var best: Float = 999
            for (cx, cy) in centers {
                for ox in [-Float(w), 0, Float(w)] {
                    for oy in [-Float(h), 0, Float(h)] {
                        let dx = Float(x) + 0.5 - (cx + ox), dy = Float(y) + 0.5 - (cy + oy)
                        best = min(best, (dx * dx + dy * dy).squareRoot())
                    }
                }
            }
            let cov = clamp(2.4 - best, 0, 1)
            let v = blendByte(245, 36, t: cov)
            return (v, v, v, 255)
        }
    }

    private static func makeBrick() -> Pattern {
        build(id: 11, name: "Brick", width: 32, height: 16) { x, y in
            let row = y / 8
            let ly = y % 8
            let sx = (x + (row % 2 == 1 ? 16 : 0)) % 32
            if ly == 0 || sx == 0 { return (204, 198, 190, 255) }
            let vary = ((x * 7 + y * 13) % 11) - 5
            let r = UInt8(clamp(176 + vary, 0, 255))
            let g = UInt8(clamp(92 + vary / 2, 0, 255))
            let b = UInt8(clamp(74 + vary / 2, 0, 255))
            return (r, g, b, 255)
        }
    }

    private static func makeFineNoise() -> Pattern {
        build(id: 12, name: "Fine Grain", width: 64, height: 64) { x, y in
            var h = UInt32(truncatingIfNeeded: x) &* 0x9E3779B9 ^ UInt32(truncatingIfNeeded: y) &* 0x85EBCA6B ^ 0x517CC1B7
            h = (h ^ (h >> 16)) &* 0x7FEB352D
            h = (h ^ (h >> 15)) &* 0x846CA68B
            let n = Int((h ^ (h >> 16)) & 0x3F) - 32
            let v = UInt8(clamp(192 + n, 0, 255))
            return (v, v, v, 255)
        }
    }
}

extension Pattern {
    package init(id: UUID, name: String, size: IntSize, bytes: Data, words: Data?, floats: Data?) {
        self.init(id: id, name: name, width: size.width, height: size.height, rgba8: bytes)
        rgba16 = words
        rgba32f = floats
    }

    var hasValidFillPlanes: Bool {
        guard !isEmpty, rgba16 == nil || exactData != nil else { return false }
        guard let rgba32f else { return true }
        guard rgba16 == nil, rgba32f.count == rgba8.count * 4 else { return false }
        return rgba32f.withUnsafeBytes { raw in
            (0..<(width * height)).allSatisfy {
                let pixel = raw.loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self)
                return pixel.x.isFinite && pixel.y.isFinite && pixel.z.isFinite && (0...1).contains(pixel.w)
            }
        }
    }

    func fillTable() -> [SIMD4<Float>] {
        if let rgba32f {
            return rgba32f.withUnsafeBytes { raw in
                (0..<(width * height)).map { raw.loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self) }
            }
        }
        if let rgba16 {
            return rgba16.withUnsafeBytes { raw in
                (0..<(width * height)).map {
                    PixelConversion.unpackRGBA16(raw.loadUnaligned(fromByteOffset: $0 * 8, as: SIMD4<UInt16>.self))
                }
            }
        }
        return rgba8.withUnsafeBytes { raw in
            (0..<(width * height)).map {
                PixelConversion.unpackRGBA8(raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))
            }
        }
    }

    package var fillFormat: PixelFormat { rgba32f != nil ? .rgba32f : rgba16 != nil ? .rgba16u : .rgba8 }

    func mappingFillColors(to format: PixelFormat, _ convert: (RGBA) throws -> RGBA) rethrows -> Self {
        let source = rgba32f ?? rgba16 ?? rgba8
        let stride = fillFormat.bytesPerPixel
        let colors = try source.withUnsafeBytes { raw in
            try (0..<(width * height)).map { i -> RGBA in
                let offset = i * stride
                let straight: RGBA
                switch stride {
                case 16: straight = RGBA(premultiplied: raw.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self))
                case 8: straight = RGBA(SIMD4<Float>(raw.loadUnaligned(fromByteOffset: offset, as: SIMD4<UInt16>.self)) / 65535)
                default: straight = RGBA(SIMD4<Float>(raw.loadUnaligned(fromByteOffset: offset, as: SIMD4<UInt8>.self)) / 255)
                }
                return try convert(straight)
            }
        }
        var output: Pattern
        switch format {
        case .rgba32f, .rgba16f:
            output = Pattern(name: name, size: size, floatPixels: colors.map {
                let pixel = $0.premultiplied
                return format == .rgba16f ? SIMD4<Float>(SIMD4<Float16>(pixel)) : pixel
            })
        case .rgba16u:
            output = Pattern(name: name, size: size, words: colors.map { color in
                SIMD4(Exact16.quantize(color.r), Exact16.quantize(color.g), Exact16.quantize(color.b), Exact16.quantize(color.a))
            })
        case .rgba8:
            let bytes = colors.map { SIMD4<UInt8>(clamping: SIMD4<Int32>((simd_clamp($0.simd, .zero, .one) * 255).rounded(.toNearestOrAwayFromZero))) }
            output = Pattern(name: name, width: width, height: height, rgba8: bytes.withUnsafeBytes { Data($0) })
        }
        output.id = id
        return output
    }
}
