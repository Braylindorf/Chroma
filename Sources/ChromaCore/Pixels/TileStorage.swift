// CONTRACT. Internals may be optimized; keep the public API.
import Darwin
import simd
import Synchronization

/// How a document stores layer pixels.
/// Working buffers (`PixelBuffer`) are always premultiplied Float16; tiles convert at the edges.
public enum PixelFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 8 bits per channel, **straight** (non-premultiplied) alpha: the working profile's own codes.
    /// Alpha that rounds to zero clears all channels. Near zero alpha, half-float working
    /// buffers have less precision for premultiplied colors, and 8-bit alpha steps are more visible.
    /// 4 bytes per pixel. Metal: `.rgba8Unorm` (shaders premultiply after sampling).
    case rgba8
    /// 16-bit half float per channel, premultiplied. 8 bytes per pixel. Metal: `.rgba16Float`.
    case rgba16f
    /// Full-range little-endian straight RGBA16, including RGB at zero alpha.
    case rgba16u
    /// 32-bit float per channel, premultiplied. 16 bytes per pixel. Metal: `.rgba32Float`.
    case rgba32f

    public var id: String { rawValue }
    public var bytesPerPixel: Int {
        switch self { case .rgba8: 4; case .rgba16f, .rgba16u: 8; case .rgba32f: 16 }
    }
    public var bitDepth: BitDepth {
        switch self { case .rgba8: .eight; case .rgba16f, .rgba16u: .sixteen; case .rgba32f: .thirtyTwo }
    }
    public var displayName: String { bitDepth.displayName }
    /// Whether stored color channels are premultiplied by alpha.
    public var isPremultiplied: Bool { self == .rgba16f || self == .rgba32f }

    /// Explanation shared by tools, commands, and engine operations awaiting exact-sample support.
    public static let exact16BitEditingUnavailableReason = "This operation is unavailable for 16-bit pixels."
}

/// Page-aligned pixel memory for one 256×256 tile. A reference type so the GPU can alias it
/// without copying (`MTLDevice.makeBuffer(bytesNoCopy:)`): whoever aliases it must keep the
/// storage alive for as long as the GPU may read it.
///
/// Treat a storage as **immutable once shared**: `Tile` copies it before writing unless it is
/// uniquely referenced, so an aliasing GPU cache that retains the storage always sees stable bytes.
public final class TileStorage: @unchecked Sendable {
    public static let alignment = 16_384

    public let format: PixelFormat
    public let byteCount: Int
    /// Start of the pixel bytes (row-major, top row first, `Tile.size * format.bytesPerPixel` bytes per row).
    public let baseAddress: UnsafeMutableRawPointer
    /// Set when every pixel is identical (format-specific bit pattern, tagged by format); such
    /// storages are interned and shared, and GPU caches may share one texture for them.
    public internal(set) var uniformBits: UInt64?

    public var bytesPerRow: Int { Tile.size * format.bytesPerPixel }

    init(format: PixelFormat, zeroed: Bool = true) {
        self.format = format
        byteCount = Tile.size * Tile.size * format.bytesPerPixel
        var p: UnsafeMutableRawPointer?
        guard posix_memalign(&p, Self.alignment, byteCount) == 0, let p else { fatalError("Out of memory allocating a tile") }
        if zeroed { memset(p, 0, byteCount) }
        baseAddress = p
    }

    deinit { free(baseAddress) }

    func copy() -> TileStorage {
        let c = TileStorage(format: format, zeroed: false)
        memcpy(c.baseAddress, baseAddress, byteCount)
        return c
    }

    /// Bit pattern of pixel 0, tagged so different formats never collide (rgba8 sets bit 63).
    var firstPixelBits: UInt64 {
        switch format {
        case .rgba8: UInt64(baseAddress.load(as: UInt32.self)) | (1 << 63)
        case .rgba16f, .rgba16u: baseAddress.load(as: UInt64.self)
        case .rgba32f: baseAddress.load(fromByteOffset: 8, as: UInt64.self)
        }
    }

    /// Recomputes `uniformBits` by comparing every pixel to the first.
    func detectUniform() -> UInt64? {
        let bpp = format.bytesPerPixel
        let first = baseAddress
        let equal = memcmp(first, first + bpp, byteCount - bpp) == 0
        // memcmp(p, p+bpp, n-bpp) == 0 ⇔ the sequence is periodic with period bpp ⇔ all pixels equal.
        return equal ? firstPixelBits : nil
    }

    // MARK: Interning of uniform tiles

    private struct Weak { weak var storage: TileStorage? }
    private struct UniformKey: Hashable {
        let format: PixelFormat
        let bits: UInt64
        let extraBits: UInt64
    }
    private static let pool = Mutex<[UniformKey: Weak]>([:])
    private static let clear8 = makeClear(.rgba8)
    private static let clear16 = makeClear(.rgba16f)
    private static let clear16u = makeClear(.rgba16u)
    private static let clear32 = makeClear(.rgba32f)

    private static func makeClear(_ format: PixelFormat) -> TileStorage {
        let storage = TileStorage(format: format)
        storage.uniformBits = storage.firstPixelBits
        return storage
    }

    static func clear(_ format: PixelFormat) -> TileStorage {
        switch format { case .rgba8: clear8; case .rgba16f: clear16; case .rgba16u: clear16u; case .rgba32f: clear32 }
    }

    /// Returns a shared storage equal to `candidate` when it's uniform, else `candidate` itself.
    static func interned(_ candidate: TileStorage) -> TileStorage {
        guard let bits = candidate.detectUniform() else { candidate.uniformBits = nil; return candidate }
        let extra = candidate.format == .rgba32f ? candidate.baseAddress.load(as: UInt64.self) : 0
        let clear = clear(candidate.format)
        if bits == clear.uniformBits, extra == 0 { return clear }
        let key = UniformKey(format: candidate.format, bits: bits, extraBits: extra)
        return pool.withLock { entries in
            if let existing = entries[key]?.storage { return existing }
            if entries.count.isMultiple(of: 64) { entries = entries.filter { $0.value.storage != nil } }
            candidate.uniformBits = bits
            entries[key] = Weak(storage: candidate)
            return candidate
        }
    }

}

// MARK: - Pixel conversion between storage formats and premultiplied Float16 working buffers

public enum PixelConversion {
    /// Expands or narrows straight integer samples without changing their association.
    static func convertStraightIntegers(_ source: UnsafeRawPointer, to target: UnsafeMutableRawPointer,
                                        from format: PixelFormat, count: Int) {
        if format == .rgba8 {
            let bytes = source.assumingMemoryBound(to: UInt8.self)
            let words = target.assumingMemoryBound(to: UInt16.self)
            for i in 0..<(count * 4) { words[i] = UInt16(bytes[i]) * 257 }
        } else {
            let words = source.assumingMemoryBound(to: UInt16.self)
            let bytes = target.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(count * 4) { bytes[i] = UInt8((UInt32(words[i]) + 128) / 257) }
        }
    }

    /// Converts `count` pixels of `format` at `src` to premultiplied Float16 at `dst`.
    @inline(__always)
    public static func toFloat16(_ src: UnsafeRawPointer, format: PixelFormat, _ dst: UnsafeMutablePointer<Float16>, count: Int) {
        if format == .rgba16f {
            dst.update(from: src.assumingMemoryBound(to: Float16.self), count: count * 4)
            return
        }
        if format == .rgba32f {
            let input = src.assumingMemoryBound(to: Float.self)
            for i in 0..<(count * 4) { dst[i] = Float16(input[i]) }
            return
        }
        if format == .rgba16u {
            let input = src.assumingMemoryBound(to: SIMD4<UInt16>.self)
            let out = UnsafeMutableRawPointer(dst)
            for i in 0..<count {
                let value = simd_half(unpackRGBA16(input[i]))
                out.storeBytes(of: unsafeBitCast(value, to: UInt64.self), toByteOffset: i * 8, as: UInt64.self)
            }
            return
        }
        let out = UnsafeMutableRawPointer(dst)
        var i = 0
        while i + 2 <= count {
            let bytes = src.loadUnaligned(fromByteOffset: i * 4, as: UInt64.self)
            let lo = simd_half(unpackRGBA8(UInt32(truncatingIfNeeded: bytes)))
            let hi = simd_half(unpackRGBA8(UInt32(truncatingIfNeeded: bytes >> 32)))
            // Arbitrary rectangle slices need not start at a SIMD alignment boundary.
            out.storeBytes(of: unsafeBitCast(SIMD8(lowHalf: lo, highHalf: hi), to: SIMD2<UInt64>.self),
                           toByteOffset: i * 8, as: SIMD2<UInt64>.self)
            i += 2
        }
        if i < count {
            let pixel = simd_half(unpackRGBA8(src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
            out.storeBytes(of: unsafeBitCast(pixel, to: UInt64.self), toByteOffset: i * 8, as: UInt64.self)
        }
    }

    /// Converts `count` premultiplied Float16 pixels to `format` (rgba8: unpremultiply, clamp, round).
    @inline(__always)
    public static func fromFloat16(_ src: UnsafePointer<Float16>, _ dst: UnsafeMutableRawPointer, format: PixelFormat, count: Int) {
        if format == .rgba16f {
            dst.assumingMemoryBound(to: Float16.self).update(from: src, count: count * 4)
            return
        }
        if format == .rgba32f {
            let output = dst.assumingMemoryBound(to: Float.self)
            for i in 0..<(count * 4) { output[i] = Float(src[i]) }
            return
        }
        if format == .rgba16u {
            let input = UnsafeRawPointer(src)
            for i in 0..<count {
                let half = input.loadUnaligned(fromByteOffset: i * 8, as: SIMD4<Float16>.self)
                dst.storeBytes(of: packRGBA16(simd_float(half), minimumAlpha: .leastNonzeroMagnitude), toByteOffset: i * 8, as: UInt64.self)
            }
            return
        }
        let input = UnsafeRawPointer(src)
        var i = 0
        while i + 2 <= count {
            let pair = input.loadUnaligned(fromByteOffset: i * 8, as: SIMD8<Float16>.self)
            let lo = packRGBA8(simd_float(pair.lowHalf))
            let hi = packRGBA8(simd_float(pair.highHalf))
            let bits = UInt64(lo) | (UInt64(hi) << 32)
            dst.storeBytes(of: bits, toByteOffset: i * 4, as: UInt64.self)
            i += 2
        }
        if i < count {
            let half = input.loadUnaligned(fromByteOffset: i * 8, as: SIMD4<Float16>.self)
            dst.storeBytes(of: packRGBA8(simd_float(half)), toByteOffset: i * 4, as: UInt32.self)
        }
    }

    /// Reads a premultiplied pixel directly from tile storage.
    @inline(__always)
    package static func read(_ source: UnsafeRawPointer, at index: Int, format: PixelFormat) -> SIMD4<Float> {
        switch format {
        case .rgba8: unpackRGBA8(source.load(fromByteOffset: index * 4, as: UInt32.self))
        case .rgba16f: simd_float(source.load(fromByteOffset: index * 8, as: SIMD4<Float16>.self))
        case .rgba16u: unpackRGBA16(source.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self))
        case .rgba32f: source.load(fromByteOffset: index * 16, as: SIMD4<Float>.self)
        }
    }

    /// Writes a premultiplied pixel directly into tile storage.
    @inline(__always)
    package static func write(_ pixel: SIMD4<Float>, to destination: UnsafeMutableRawPointer, at index: Int,
                              format: PixelFormat) {
        switch format {
        case .rgba8: destination.storeBytes(of: packRGBA8(pixel), toByteOffset: index * 4, as: UInt32.self)
        case .rgba16f: destination.storeBytes(of: simd_half(pixel), toByteOffset: index * 8, as: SIMD4<Float16>.self)
        case .rgba16u: destination.storeBytes(of: packRGBA16(pixel), toByteOffset: index * 8, as: UInt64.self)
        case .rgba32f: destination.storeBytes(of: pixel, toByteOffset: index * 16, as: SIMD4<Float>.self)
        }
    }

    @inlinable @inline(__always)
    package static func unpackRGBA16(_ bits: SIMD4<UInt16>) -> SIMD4<Float> {
        let straight = simd_float(bits) * (1 / 65535)
        return straight * SIMD4(straight.w, straight.w, straight.w, 1)
    }

    @inline(__always)
    package static func packRGBA16(_ color: SIMD4<Float>, minimumAlpha: Float = 0.5 / 65535) -> UInt64 {
        guard color.w >= minimumAlpha else { return 0 }
        let scale = color.w == 1 ? 65535 : 65535 / color.w
        let scaled = color * SIMD4(scale, scale, scale, 65535) + 0.5
        return unsafeBitCast(simd_ushort_sat(scaled), to: UInt64.self)
    }

    /// Decodes one little-endian straight-alpha RGBA8 pixel without a Float16 intermediate.
    @inlinable @inline(__always)
    package static func unpackRGBA8(_ bits: UInt32) -> SIMD4<Float> {
        let color = simd_float(unsafeBitCast(bits, to: SIMD4<UInt8>.self)) * (1 / 255)
        let a = color.w
        return color * SIMD4(a, a, a, 1)
    }

    /// Encodes one premultiplied working pixel as little-endian straight-alpha RGBA8.
    /// Dither is a signed offset in byte levels, applied to RGB only at quantization.
    @inlinable @inline(__always)
    package static func packRGBA8(_ color: SIMD4<Float>, dither: Float = 0) -> UInt32 {
        guard color.w >= 0.5 / 255 else { return 0 }
        let scale = color.w == 1 ? 255 : 255 / color.w
        let bias = dither + 0.5
        let scaled = color * SIMD4(scale, scale, scale, 255) + SIMD4(bias, bias, bias, 0.5)
        // The Accelerate SIMD intrinsic saturates before narrowing to bytes.
        return unsafeBitCast(simd_uchar_sat(scaled), to: UInt32.self)
    }
}
