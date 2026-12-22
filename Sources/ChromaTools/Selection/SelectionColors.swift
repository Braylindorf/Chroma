import ChromaCore
import Dispatch
import simd

/// Straight device RGBA for color matching. Exact rasters retain their native tile snapshot. Integer pixels can keep a
/// color under alpha 0. Nobody sees it, so such a pixel reads as zero, like one that was never painted.
struct SelectionColors: Sendable {
    let size: IntSize
    private let pixels: [UInt8]
    private var exactRaster: RasterContent? = nil
    private var exactFill: SIMD4<UInt16>? = nil

    var maximum: Int { exactRaster == nil && exactFill == nil ? 255 : 65535 }
    var codesPerByte: Int { maximum / 255 }

    /// Converts a premultiplied Float16 image, one band of rows per core.
    init(_ image: PixelBuffer) {
        size = image.size
        let count = image.width * image.height
        pixels = [UInt8](unsafeUninitializedCapacity: count * 4) { destination, initialized in
            let out = SendablePointer(UnsafeMutableRawPointer(destination.baseAddress))
            image.data.withUnsafeBytes { source in
                let input = SendablePointer(UnsafeMutableRawPointer(mutating: source.baseAddress))
                let width = image.width
                Self.forEachBand(rows: image.height) { rows in
                    guard let input = input.value, let out = out.value else { return }
                    for i in rows.lowerBound * width..<rows.upperBound * width {
                        let half = input.loadUnaligned(fromByteOffset: i * 8, as: SIMD4<Float16>.self)
                        Self.store(simd_float(half), into: out + i * 4)
                    }
                }
            }
            initialized = count * 4
        }
    }

    /// Reads a layer's raster straight from its tiles (no intermediate canvas-sized Float16 buffer).
    /// 8-bit tiles already hold straight RGBA8. Outside the raster is transparent.
    init(raster: RasterContent, canvas: IntSize) {
        size = canvas
        if raster.surface.format == .rgba16u {
            exactRaster = raster
            pixels = []
            return
        }
        let canvasRect = IntRect(size: canvas)
        let tiles = Array(raster.surface.tiles)
        pixels = [UInt8](unsafeUninitializedCapacity: canvas.area * 4) { destination, initialized in
            destination.initialize(repeating: 0)
            let out = SendablePointer(UnsafeMutableRawPointer(destination.baseAddress))
            DispatchQueue.concurrentPerform(iterations: tiles.count) { n in
                let (coord, tile) = tiles[n]
                let tileRect = TiledSurface.tileRect(coord).offset(by: raster.offset)
                let r = tileRect.intersection(canvasRect)
                guard !r.isEmpty, let out = out.value else { return }
                tile.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    let bytesPerPixel = tile.format.bytesPerPixel
                    let rowBytes = Tile.size * bytesPerPixel
                    @inline(__always)
                    func forEachRow(_ body: (UnsafeRawPointer, UnsafeMutableRawPointer) -> Void) {
                        for y in r.minY..<r.maxY {
                            let source = base + (y - tileRect.y) * rowBytes + (r.minX - tileRect.x) * bytesPerPixel
                            let target = out + (y * canvas.width + r.minX) * 4
                            body(source, target)
                        }
                    }
                    switch tile.format {
                    case .rgba8:
                        forEachRow { source, target in
                            for x in 0..<r.width {
                                let pixel = source.loadUnaligned(fromByteOffset: x * 4, as: SIMD4<UInt8>.self)
                                target.storeBytes(of: pixel.w == 0 ? .zero : pixel, toByteOffset: x * 4, as: SIMD4<UInt8>.self)
                            }
                        }
                    case .rgba16f:
                        forEachRow { source, target in
                            for x in 0..<r.width {
                                let half = source.loadUnaligned(fromByteOffset: x * 8, as: SIMD4<Float16>.self)
                                Self.store(simd_float(half), into: target + x * 4)
                            }
                        }
                    case .rgba32f:
                        forEachRow { source, target in
                            for x in 0..<r.width {
                                let rgba = source.loadUnaligned(fromByteOffset: x * 16, as: SIMD4<Float>.self)
                                // Direct division also works when a tiny positive alpha has no finite reciprocal.
                                let alpha = rgba.w > 0 ? rgba.w : 1
                                Self.storeStraight(rgba / SIMD4(alpha, alpha, alpha, 1), into: target + x * 4)
                            }
                        }
                    case .rgba16u:
                        preconditionFailure("Exact 16-bit rasters are sampled through the raster snapshot.")
                    }
                }
            }
            initialized = canvas.area * 4
        }
    }

    /// One uniform color over the canvas (fill layers).
    init(fill color: RGBA, canvas: IntSize, exact: Bool = false) {
        size = canvas
        if exact {
            exactFill = Self.words(color)
            pixels = []
            return
        }
        let byte = Self.bytes(color.premultiplied)
        pixels = [UInt8](unsafeUninitializedCapacity: canvas.area * 4) { destination, initialized in
            for i in 0..<canvas.area {
                destination[i * 4] = byte.x; destination[i * 4 + 1] = byte.y
                destination[i * 4 + 2] = byte.z; destination[i * 4 + 3] = byte.w
            }
            initialized = canvas.area * 4
        }
    }

    @inline(__always)
    private static func store(_ premultiplied: SIMD4<Float>, into out: UnsafeMutableRawPointer) {
        var rgba = premultiplied
        if rgba.w > 0 {
            let inv = 1 / rgba.w
            rgba *= SIMD4(inv, inv, inv, 1)
        }
        storeStraight(rgba, into: out)
    }

    @inline(__always)
    private static func storeStraight(_ rgba: SIMD4<Float>, into out: UnsafeMutableRawPointer) {
        // SIMD min and max keep NaN and infinity out of the integer conversion.
        let bounded = simd_clamp(rgba, .zero, SIMD4(repeating: 1))
        out.storeBytes(of: simd_uchar(bounded * 255 + 0.5), as: SIMD4<UInt8>.self)
    }

    private static func forEachBand(rows: Int, _ body: @Sendable (Range<Int>) -> Void) {
        let bands = max(1, min(rows, 64))
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            body(rows * band / bands..<rows * (band + 1) / bands)
        }
    }

    @inline(__always)
    subscript(i: Int) -> SIMD4<UInt16> {
        precondition(i >= 0 && i < size.area)
        if let raster = exactRaster {
            let pixel = raster.exact16Pixel(at: IntPoint(x: i % size.width, y: i / size.width)) ?? .zero
            return pixel.w == 0 ? .zero : pixel
        }
        if let exactFill { return exactFill }
        return pixels.withUnsafeBytes { SIMD4<UInt16>(clamping: $0.loadUnaligned(fromByteOffset: i * 4, as: SIMD4<UInt8>.self)) }
    }

    /// One byte for each pixel, from its color alone. Runs on every core.
    func map(_ value: @Sendable (SIMD4<UInt16>) -> UInt8) -> GrayBuffer {
        if let exactRaster { return Self.map(exactRaster, canvas: size, value) }
        if let exactFill { return GrayBuffer(size: size, value: value(exactFill)) }
        var output = GrayBuffer(size: size)
        let width = size.width
        output.data.withUnsafeMutableBytes { destination in
            let out = SendablePointer(destination.baseAddress)
            pixels.withUnsafeBytes { source in
                let input = SendablePointer(UnsafeMutableRawPointer(mutating: source.baseAddress))
                Self.forEachBand(rows: size.height) { rows in
                    guard let input = input.value, let out = out.value else { return }
                    var run = SIMD4<UInt8>.zero
                    var byte = value(.zero)
                    for i in rows.lowerBound * width..<rows.upperBound * width {
                        let pixel = input.loadUnaligned(fromByteOffset: i * 4, as: SIMD4<UInt8>.self)
                        if pixel != run {
                            run = pixel
                            byte = value(SIMD4<UInt16>(truncatingIfNeeded: pixel))
                        }
                        out.storeBytes(of: byte, toByteOffset: i, as: UInt8.self)
                    }
                }
            }
        }
        return output
    }

    private static func map(_ raster: RasterContent, canvas: IntSize, _ value: @Sendable (SIMD4<UInt16>) -> UInt8) -> GrayBuffer {
        // Outside its tiles the raster is transparent.
        let clear = value(.zero)
        var output = GrayBuffer(size: canvas, value: clear)
        let canvasRect = IntRect(size: canvas)
        let tiles = Array(raster.surface.tiles)
        output.data.withUnsafeMutableBytes { destination in
            let out = SendablePointer(destination.baseAddress)
            DispatchQueue.concurrentPerform(iterations: tiles.count) { n in
                let (coord, tile) = tiles[n]
                let tileRect = TiledSurface.tileRect(coord).offset(by: raster.offset)
                let r = tileRect.intersection(canvasRect)
                guard !r.isEmpty, let out = out.value else { return }
                tile.withUnsafeBytes { words in
                    var run = SIMD4<UInt16>.zero
                    var byte = clear
                    for y in r.minY..<r.maxY {
                        let source = (y - tileRect.y) * Tile.size - tileRect.x
                        for x in r.minX..<r.maxX {
                            let pixel = words.load(fromByteOffset: (source + x) * 8, as: SIMD4<UInt16>.self)
                            if pixel != run {
                                run = pixel
                                byte = pixel.w == 0 ? clear : value(pixel)
                            }
                            out.storeBytes(of: byte, toByteOffset: y * canvas.width + x, as: UInt8.self)
                        }
                    }
                }
            }
        }
        return output
    }

    static func bytes(_ pixel: SIMD4<Float>) -> SIMD4<UInt8> {
        let inverseAlpha: Float = pixel.w > 0 ? 1 / pixel.w : 0
        return SIMD4(coverageByte(pixel.x * inverseAlpha), coverageByte(pixel.y * inverseAlpha),
                     coverageByte(pixel.z * inverseAlpha), coverageByte(pixel.w))
    }

    private static func words(_ color: RGBA) -> SIMD4<UInt16> {
        let alpha = Exact16.quantize(color.a)
        return alpha == 0 ? .zero : SIMD4(Exact16.quantize(color.r), Exact16.quantize(color.g), Exact16.quantize(color.b), alpha)
    }

    func target(_ color: RGBA) -> SIMD4<UInt16> {
        maximum == 65535 ? Self.words(color) : SIMD4<UInt16>(clamping: Self.bytes(color.premultiplied))
    }

    func tolerance(_ value: Double) -> Int {
        value.isFinite ? Int((clamp(value, 0, 255) * Double(codesPerByte)).rounded()) : 0
    }

    @inline(__always)
    static func distance(_ a: SIMD4<UInt16>, _ b: SIMD4<UInt16>) -> Int {
        max(abs(Int(a.x) - Int(b.x)), abs(Int(a.y) - Int(b.y)),
            abs(Int(a.z) - Int(b.z)), abs(Int(a.w) - Int(b.w)))
    }

    @inline(__always)
    func neighbors(of i: Int) -> (Int, Int, Int, Int) {
        let x = i % size.width
        return (x > 0 ? i - 1 : -1, x + 1 < size.width ? i + 1 : -1,
                i >= size.width ? i - size.width : -1, i + size.width < size.area ? i + size.width : -1)
    }

    /// Flood fills from `seeds` (already set in `mask`) through 4-connected pixels `accepts(from, to)`
    /// admits, setting them to 255. Returns the bounds of the seeds and every pixel it set.
    @discardableResult
    func flood(from seeds: [Int], into mask: inout [UInt8], accepts: (Int, Int) -> Bool) -> IntRect? {
        let width = size.width, area = size.area
        var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
        mask.withUnsafeMutableBufferPointer { mask in
            var stack = seeds
            while let point = stack.popLast() {
                let y = point / width, x = point - y * width
                if x < x0 { x0 = x }; if x > x1 { x1 = x }
                if y < y0 { y0 = y }; if y > y1 { y1 = y }
                let left = x > 0 ? point - 1 : -1, right = x + 1 < width ? point + 1 : -1
                let up = point >= width ? point - width : -1, down = point + width < area ? point + width : -1
                for offset in 0..<4 {
                    let candidate = offset == 0 ? left : offset == 1 ? right : offset == 2 ? up : down
                    if candidate >= 0, mask[candidate] == 0, accepts(point, candidate) {
                        mask[candidate] = 255
                        stack.append(candidate)
                    }
                }
            }
        }
        return x1 < x0 ? nil : IntRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// Fractional coverage for near-matching pixels next to the selection, within `region` (default: all).
    func antialias(_ mask: GrayBuffer, target: SIMD4<UInt16>, limit: Int, in region: IntRect? = nil) -> GrayBuffer {
        guard limit < maximum else { return mask }
        let fringe = 24 * codesPerByte
        var output = mask
        let r = (region ?? mask.bounds).intersection(mask.bounds)
        guard !r.isEmpty else { return output }
        for y in r.minY..<r.maxY { for i in y * mask.width + r.minX..<y * mask.width + r.maxX where mask.data[i] == 0 {
            // Assign fractional coverage to edge colors that nearly pass the tolerance. Keep
            // high-contrast straight edges hard and avoid filling disconnected regions.
            let distance = Self.distance(self[i], target)
            let excess = distance - limit
            guard excess > 0, excess < fringe else { continue }
            let (left, right, up, down) = neighbors(of: i)
            if (left >= 0 && mask.data[left] != 0) || (right >= 0 && mask.data[right] != 0)
                || (up >= 0 && mask.data[up] != 0) || (down >= 0 && mask.data[down] != 0) {
                output.data[i] = UInt8((fringe - excess) * 127 / fringe)
            }
        } }
        return output
    }
}

/// Buckets have a width of tolerance + 1, so only adjacent buckets can contain a match.
/// Keep the original sample values for an exact per-channel tolerance check.
struct SelectionColorModel {
    private var samples: Set<SIMD4<UInt16>> = []
    private var buckets: [Int: [SIMD4<UInt16>]] = [:]
    private let maximum: Int
    let tolerance: Int

    init(colors: SelectionColors, mask: GrayBuffer, tolerance: Int) {
        self.tolerance = tolerance
        maximum = colors.maximum
        guard tolerance < maximum else { return }
        for i in mask.data.indices where mask.data[i] > 0 {
            let color = colors[i]
            if samples.insert(color).inserted, tolerance > 0 {
                let step = tolerance + 1
                let key = Self.key(Int(color.x) / step, Int(color.y) / step, Int(color.z) / step, Int(color.w) / step)
                buckets[key, default: []].append(color)
            }
        }
    }

    func contains(_ color: SIMD4<UInt16>) -> Bool {
        if tolerance == maximum || samples.contains(color) { return true }
        if tolerance == 0 { return false }
        let step = tolerance + 1
        func range(_ channel: UInt16) -> ClosedRange<Int> {
            max(0, Int(channel) - tolerance) / step ... min(maximum, Int(channel) + tolerance) / step
        }
        for r in range(color.x) {
            for g in range(color.y) {
                for b in range(color.z) {
                    for a in range(color.w) {
                        if let bucket = buckets[Self.key(r, g, b, a)],
                           bucket.contains(where: { SelectionColors.distance($0, color) <= tolerance }) {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    private static func key(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> Int {
        r << 48 | g << 32 | b << 16 | a
    }
}

/// A raw pointer shared with `concurrentPerform` workers that write disjoint ranges.
private struct SendablePointer: @unchecked Sendable {
    let value: UnsafeMutableRawPointer?
    init(_ value: UnsafeMutableRawPointer?) { self.value = value }
}
