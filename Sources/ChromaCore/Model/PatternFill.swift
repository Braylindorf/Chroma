import CoreGraphics
import CryptoKit
import Foundation
import Synchronization
import simd

/// A periodically tiled image behind the layer's coverage. Scale is a multiplier (1 = 100%).
public struct PatternFill: Hashable, Sendable {
    package let storage: PatternFillPixels
    package var placement: Placement

    public var pattern: Pattern {
        get { storage.pattern }
        set { self = Self(storage: PatternFillPixels(newValue), placement: placement) }
    }

    /// Positive angles turn counterclockwise in the document.
    public var angle: Double {
        get { placement.angle }
        set { placement.angle = newValue }
    }

    public var scale: Double {
        get { placement.scale }
        set { placement.scale = newValue }
    }

    /// The pattern's origin in document pixels.
    public var offset: SIMD2<Double> {
        get { placement.offset }
        set { placement.offset = newValue }
    }

    public var linkWithLayer: Bool {
        get { placement.linkWithLayer }
        set { placement.linkWithLayer = newValue }
    }

    public init(pattern: Pattern, scale: Double = 1, angle: Double = 0,
                offset: SIMD2<Double> = .zero, linkWithLayer: Bool = true) {
        self.init(storage: PatternFillPixels(pattern),
                  placement: Placement(scale: scale, angle: angle, offset: offset, linkWithLayer: linkWithLayer))
    }

    package init(storage: PatternFillPixels, placement: Placement) {
        self.storage = storage
        self.placement = placement
    }

    package struct Placement: Codable, Hashable, Sendable {
        var scale: Double
        var angle: Double
        var offset: SIMD2<Double>
        var linkWithLayer: Bool
        // The linear part of document edits, including nonuniform resizing and reflection.
        package var basis = SIMD4<Double>(1, 0, 0, 1)
        var domain: [SIMD2<Double>]?
        /// Missing in documents that sample every pattern smoothly at pixel centers.
        package var usesPixelGrid: Bool? = true

        package init(scale: Double, angle: Double, offset: SIMD2<Double>, linkWithLayer: Bool) {
            self.scale = scale
            self.angle = angle
            self.offset = offset
            self.linkWithLayer = linkWithLayer
        }

        package var isValid: Bool {
            let determinant = basis.x * basis.w - basis.y * basis.z
            return (0.01...10).contains(scale) && angle.isFinite
                && abs(offset.x) <= 1e12 && abs(offset.y) <= 1e12
                && (0..<4).allSatisfy { abs(basis[$0]) <= 1e8 }
                && abs(determinant) >= 1e-12
                && (0..<4).allSatisfy { abs(basis[$0] / determinant) <= 1e8 }
                && (domain.map { points in
                    points.count == 4 && points.allSatisfy { abs($0.x) <= 1e12 && abs($0.y) <= 1e12 }
                } ?? true)
        }
    }

    public var isValid: Bool { storage.isValid && placement.isValid }

    package func applying(_ transform: CGAffineTransform) -> Self {
        var result = self
        // Moves, flips and quarter turns must add up exactly. Any other transform keeps every bit, because a later one can
        // enlarge what it loses.
        let sides = [transform.a, transform.b, transform.c, transform.d].map(abs)
        let exact = placement.usesPixelGrid == true && (sides == [1, 0, 0, 1] || sides == [0, 1, 1, 0])
        let start = exact ? PatternFillGrid.kept(offset) : offset
        let origin = CGPoint(x: start.x, y: start.y).applying(transform)
        result.offset = SIMD2(Double(origin.x), Double(origin.y))
        if exact { result.offset = PatternFillGrid.kept(result.offset) }
        let b = placement.basis
        result.placement.basis = SIMD4(
            transform.a * b.x + transform.c * b.y, transform.b * b.x + transform.d * b.y,
            transform.a * b.z + transform.c * b.w, transform.b * b.z + transform.d * b.w)
        result.placement.domain = placement.domain?.map {
            let point = CGPoint(x: $0.x, y: $0.y).applying(transform)
            return SIMD2(Double(point.x), Double(point.y))
        }
        return result
    }

    /// Retains transparent corners when the canvas is rotated into a larger rectangle.
    package func bounded(to canvas: IntRect) -> Self {
        guard placement.domain == nil else { return self }
        var result = self
        result.placement.domain = [
            SIMD2(Double(canvas.minX), Double(canvas.minY)), SIMD2(Double(canvas.maxX), Double(canvas.minY)),
            SIMD2(Double(canvas.maxX), Double(canvas.maxY)), SIMD2(Double(canvas.minX), Double(canvas.maxY))
        ]
        return result
    }

    package var hasFiniteDomain: Bool { placement.domain != nil }

    /// Whether scale or angle place the pattern differently from documents without `usesPixelGrid`.
    package var drawsOnPixelGrid: Bool { PatternFillGrid(self) != nil }

    /// Whether another placement of the same pattern draws the same pixels on the grid, or both sample smoothly.
    package func sharesGrid(with other: Self) -> Bool { PatternFillGrid(self) == PatternFillGrid(other) }

    package var inverse: simd_double2x2 {
        let radians = angle.truncatingRemainder(dividingBy: 360) * (.pi / 180)
        // Snap quarter-turn directions to preserve exact lattice coordinates.
        let c = cos(radians), s = sin(radians)
        let u = abs(c) < 1e-15 ? 0 : c, v = abs(s) < 1e-15 ? 0 : s
        let b = placement.basis
        let deformation = simd_double2x2(SIMD2(b.x, b.y), SIMD2(b.z, b.w))
        let rotation = simd_double2x2(SIMD2(u, -v), SIMD2(v, u))
        return (deformation * rotation * scale).inverse
    }

    /// A display-only draft for placement controls. The pyramid stays reusable across scale
    /// changes and gives one filtered sample per display cell even at a distant zoom.
    package func placementPreview(zoom: Double) -> Self {
        guard placement.usesPixelGrid == true else { return self }
        if zoom >= 2.0 / 3 {
            guard let grid = PatternFillGrid(self), case .turned = grid.method,
                  grid.scale > 1 || pattern.size.area >= 512 * 512 else { return self }
        }
        var draft = self
        draft.placement.usesPixelGrid = nil
        return draft
    }

    /// A renderer that keeps its own copy of the pixels passes `loadsPixels: false` and asks `storage.level` for missing ones.
    package func sampler(footprint: Int = 1, loadsPixels: Bool = true) -> PatternFillSampler {
        PatternFillSampler(fill: self, footprint: footprint, loadsPixels: loadsPixels)
    }

    /// Draws a finite cache in document coordinates, optionally baking the layer's coverage.
    package func raster(in region: IntRect, format: PixelFormat, applying coverage: LayerCoverage? = nil) -> RasterContent {
        var raster = RasterContent(format: format)
        guard isValid else { return raster }
        let sampler = sampler()
        let coords = TiledSurface.tileCoords(covering: region)
        _ = raster.surface.editIndependentTiles(at: coords, lanes: min(4, max(1, coords.count / 4))) { coord, bytes in
            let tile = TiledSurface.tileRect(coord)
            let clipped = region.intersection(tile)
            let mask = coverage.map { MaskBakeTile($0, in: clipped, word: format == .rgba16u || format == .rgba32f) }
            var hasPixels = false
            for y in clipped.minY..<clipped.maxY {
                for x in clipped.minX..<clipped.maxX {
                    let point = IntPoint(x: x, y: y)
                    let weight = mask?.value(at: point) ?? 1
                    let sample = sampler.pixel(at: point) * weight
                    if sample.w > 0 {
                        PixelConversion.write(sample, to: bytes, at: (y - tile.y) * Tile.size + x - tile.x, format: format)
                        hasPixels = true
                    }
                }
            }
            return hasPixels
        }
        return raster
    }
}

extension PatternFill: Codable {
    private enum CodingKeys: String, CodingKey { case pattern, placement }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let placement = try fields.decode(Placement.self, forKey: .placement)
        let pixels = try fields.decode(Pattern.self, forKey: .pattern)
        self.init(storage: PatternFillPixels(pixels), placement: placement)
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .pattern, in: fields, debugDescription: "Invalid pattern fill.")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(pattern, forKey: .pattern)
        try fields.encode(placement, forKey: .placement)
    }
}

/// The immutable tile is shared by layer copies, undo, and the CPU and Metal sampling caches.
package final class PatternFillPixels: Hashable, Sendable {
    package let pattern: Pattern
    package let isValid: Bool
    package let digest: SHA256.Digest?
    /// Opaque byte patterns hold whole codes, so they round after every step.
    package let bounds: PatternFillBounds
    private let pyramid = Mutex<[PatternFillLevel]?>(nil)
    // Most recent last. The oldest placements beyond the budget are made again.
    private let placed = Mutex<[(source: PatternFillSource, level: PatternFillLevel)]>([])
    private static let placedBudget = 64 * 1024 * 1024

    package static func validSize(_ size: IntSize) -> Bool {
        (1...16384).contains(size.width) && (1...16384).contains(size.height)
            && size.width * size.height <= 4_194_304
    }

    package init(_ pattern: Pattern) {
        self.pattern = pattern
        isValid = Self.validSize(pattern.size) && pattern.hasValidFillPlanes
        bounds = switch pattern.fillFormat {
        case .rgba32f: .float
        case .rgba8 where pattern.rgba8.withUnsafeBytes({ bytes in
            stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 }
        }): .codes
        default: .unit
        }
        if isValid {
            var hash = SHA256()
            hash.update(data: pattern.rgba8)
            if let words = pattern.rgba16 { hash.update(data: words) }
            if let floats = pattern.rgba32f { hash.update(data: floats) }
            digest = hash.finalize()
        } else {
            digest = nil
        }
    }

    package static func == (a: PatternFillPixels, b: PatternFillPixels) -> Bool {
        a === b || (a.digest != nil && a.digest == b.digest && a.pattern.size == b.pattern.size
            && a.pattern.id == b.pattern.id && a.pattern.name == b.pattern.name
            && (a.pattern.rgba16 != nil) == (b.pattern.rgba16 != nil)
            && (a.pattern.rgba32f != nil) == (b.pattern.rgba32f != nil))
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(digest)
        hasher.combine(pattern.id)
        hasher.combine(pattern.size)
    }

    package var levels: [PatternFillLevel] {
        pyramid.withLock { cached in
            if let cached { return cached }
            guard isValid else { return [] }
            var level = PatternFillLevel(size: pattern.size, pixels: pattern.fillTable())
            var result = [level]
            while level.size.width > 1 || level.size.height > 1 {
                level = level.reduced()
                result.append(level)
            }
            cached = result
            return result
        }
    }

    package func level(_ source: PatternFillSource) -> PatternFillLevel {
        switch source {
        case .pyramid(let index): return levels[index]
        case .halved(0): return levels[0]
        case .halved, .turned, .taps: break
        }
        let cached = placed.withLock { cached -> PatternFillLevel? in
            guard let index = cached.lastIndex(where: { $0.source == source }) else { return nil }
            cached.append(cached.remove(at: index))
            return cached[cached.count - 1].level
        }
        if let cached { return cached }
        let made: PatternFillLevel
        switch source {
        case .pyramid: preconditionFailure()
        case .halved(let count):
            made = level(.halved(count - 1)).halved(rounds: bounds == .codes)
        case .turned(let halvings, let size, let scale, let quarters):
            made = PatternFillResize.resized(level(.halved(halvings)), to: size, scale: scale, bounds: bounds).turned(quarters)
        case .taps(let size, let scale):
            made = PatternFillLevel.taps(from: pattern.size, to: size, scale: scale)
        }
        placed.withLock { cached in
            cached.append((source, made))
            var bytes = cached.reduce(0) { $0 + $1.level.pixels.count * 16 }
            while bytes > Self.placedBudget, cached.count > 1 { bytes -= cached.removeFirst().level.pixels.count * 16 }
        }
        return made
    }
}

/// The range a pattern keeps when a cubic overshoots.
package enum PatternFillBounds: UInt32, Sendable {
    /// Float color can leave 0–1. Its alpha can't.
    case float
    case unit
    /// Unit range in whole bytes.
    case codes

    package func apply(_ value: SIMD4<Float>) -> SIMD4<Float> {
        let alpha = clamp(value.w, 0, 1)
        guard self != .float else { return SIMD4(value.x, value.y, value.z, alpha) }
        let color = simd_clamp(value, .zero, SIMD4(repeating: alpha))
        // Halves round up, even when Float32 lands just below one.
        return self == .codes ? (color * 255 + 0.5001).rounded(.down) / 255 : color
    }
}

package struct PatternFillLevel: Sendable {
    package let size: IntSize
    package let pixels: [SIMD4<Float>]

    init(size: IntSize, pixels: [SIMD4<Float>]) {
        self.size = size
        self.pixels = pixels
    }

    /// An odd side keeps its length and spans two repeats.
    static func halved(_ size: IntSize) -> IntSize {
        IntSize(width: size.width % 2 == 0 ? size.width / 2 : size.width,
                height: size.height % 2 == 0 ? size.height / 2 : size.height)
    }

    /// Averages 2 × 2 texels of the repeated pattern.
    fileprivate func halved(rounds: Bool) -> Self {
        let next = Self.halved(size)
        return Self(size: next, pixels: PatternFillResize.filled(next.width * next.height, rows: next.height) { y, output in
            let top = 2 * y % size.height * size.width, bottom = (2 * y + 1) % size.height * size.width
            for x in 0..<next.width {
                let left = 2 * x % size.width, right = (2 * x + 1) % size.width
                let sum = pixels[top + left] + pixels[top + right] + pixels[bottom + left] + pixels[bottom + right]
                // Four whole codes add up to a whole number, so ties round up exactly.
                output[x] = rounds ? (((sum * 255).rounded(.toNearestOrEven) + 2) / 4).rounded(.down) / 255 : sum / 4
            }
        })
    }

    /// Turns the pixels counterclockwise.
    fileprivate func turned(_ quarters: Int) -> Self {
        guard quarters != 0 else { return self }
        let next = quarters == 2 ? size : IntSize(width: size.height, height: size.width)
        return Self(size: next, pixels: PatternFillResize.filled(next.width * next.height, rows: next.height) { y, output in
            for x in 0..<next.width { output[x] = pixels[Self.index(x, y, in: size, quarters: quarters)] }
        })
    }

    /// Finds a texel of the turned pixels in upright pixels of `size`.
    fileprivate static func index(_ x: Int, _ y: Int, in size: IntSize, quarters: Int) -> Int {
        let p = upright(x, y, in: size, quarters: quarters)
        return p.y * size.width + p.x
    }

    fileprivate static func upright(_ x: Int, _ y: Int, in size: IntSize, quarters: Int) -> IntPoint {
        switch quarters {
        case 1: IntPoint(x: size.width - 1 - y, y: x)
        case 2: IntPoint(x: size.width - 1 - x, y: size.height - 1 - y)
        case 3: IntPoint(x: y, y: size.height - 1 - x)
        default: IntPoint(x: x, y: y)
        }
    }

    /// Two values per position, columns first: the first texel with weights 0–2, then weights 3–5.
    fileprivate static func taps(from source: IntSize, to size: IntSize, scale: Double) -> Self {
        let pixels = [(source.width, size.width), (source.height, size.height)].flatMap { count, length in
            let taps = PatternFillResize.taps(from: count, to: length, scale: scale)
            return taps.starts.enumerated().flatMap { index, start in
                let w = taps.weights[(6 * index)..<(6 * index + 6)].map { $0 }
                return [SIMD4(Float(start), w[0], w[1], w[2]), SIMD4(w[3], w[4], w[5], 0)]
            }
        }
        return Self(size: IntSize(width: pixels.count, height: 1), pixels: pixels)
    }

    /// One texel of the pattern resized through `taps`, in upright coordinates.
    fileprivate func enlarged(_ point: IntPoint, width: Int, taps: Self, bounds: PatternFillBounds) -> SIMD4<Float> {
        func position(_ index: Int) -> (first: Int, weights: SIMD8<Float>) {
            let a = taps.pixels[2 * index], b = taps.pixels[2 * index + 1]
            return (Int(a.x), SIMD8(a.y, a.z, a.w, b.x, b.y, b.z, 0, 0))
        }
        let column = position(point.x), row = position(width + point.y)
        var result = SIMD4<Float>.zero
        for m in 0..<6 {
            let y = clamp(row.first + m, 0, size.height - 1) * size.width
            var sum = SIMD4<Float>.zero
            for n in 0..<6 { sum += pixels[y + clamp(column.first + n, 0, size.width - 1)] * column.weights[n] }
            result += bounds.apply(sum) * row.weights[m]
        }
        return bounds.apply(result)
    }

    /// Area-resample each period, keeping equal-size cells even on odd axes.
    fileprivate func reduced() -> Self {
        let next = IntSize(width: max(1, size.width / 2), height: max(1, size.height / 2))
        let ratio = SIMD2(Float(size.width) / Float(next.width), Float(size.height) / Float(next.height))
        let area = ratio.x * ratio.y
        var output = [SIMD4<Float>]()
        output.reserveCapacity(next.width * next.height)
        for y in 0..<next.height {
            let top = Float(y) * ratio.y, bottom = min(Float(size.height), Float(y + 1) * ratio.y)
            for x in 0..<next.width {
                let left = Float(x) * ratio.x, right = min(Float(size.width), Float(x + 1) * ratio.x)
                var pixel = SIMD4<Float>.zero
                for sy in Int(top)..<Int(ceil(bottom)) {
                    let dy = min(bottom, Float(sy + 1)) - max(top, Float(sy))
                    for sx in Int(left)..<Int(ceil(right)) {
                        let dx = min(right, Float(sx + 1)) - max(left, Float(sx))
                        pixel += pixels[sy * size.width + sx] * (dx * dy / area)
                    }
                }
                output.append(pixel)
            }
        }
        return Self(size: next, pixels: output)
    }

    fileprivate func sample(_ coordinate: SIMD2<Float>, period: SIMD2<Float>) -> SIMD4<Float> {
        let p = coordinate * (SIMD2(Float(size.width), Float(size.height)) / period) - SIMD2(repeating: 0.5)
        let floor = p.rounded(.down)
        let f = p - floor
        let x = Pattern.wrap(Int(floor.x), size.width), y = Pattern.wrap(Int(floor.y), size.height)
        let nextX = (x + 1) % size.width, nextY = (y + 1) % size.height
        let top = pixels[y * size.width + x], bottom = pixels[nextY * size.width + x]
        let a = top * (1 - f.x) + pixels[y * size.width + nextX] * f.x
        let b = bottom * (1 - f.x) + pixels[nextY * size.width + nextX] * f.x
        return a * (1 - f.y) + b * f.y
    }
}

package struct PatternFillSampler: Sendable {
    package let axes: simd_double2x2
    package let offset: SIMD2<Double>
    /// Moves the texel coordinate from pixel centers to where the pixel grid reads them.
    private let shift: SIMD2<Double>
    package let period: SIMD2<Float>
    package let first: PatternFillLevel
    package let second: PatternFillLevel
    package let firstSource: PatternFillSource
    package let secondSource: PatternFillSource
    private let domain: [SIMD2<Double>]?
    /// The side of the block of pixels that a cell averages.
    private let block: Int
    package let mix: Float
    package let bounds: PatternFillBounds
    /// Set when copies of the repeat are turned and placed on whole pixels.
    package let turn: PatternFillTurn?
    /// Whether a cell averages several pixels of the full view.
    package var averages: Bool { block > 1 }

    fileprivate init(fill: PatternFill, footprint: Int, loadsPixels: Bool) {
        let pixels = fill.storage
        domain = fill.placement.domain
        // Documents that sample every pattern smoothly also keep their single sample in a reduced view.
        block = fill.placement.usesPixelGrid == true ? footprint : 1
        if let grid = PatternFillGrid(fill) {
            func level(_ source: PatternFillSource, _ size: IntSize) -> PatternFillLevel {
                loadsPixels ? pixels.level(source) : PatternFillLevel(size: size, pixels: [])
            }
            offset = grid.offset
            mix = 0
            bounds = pixels.bounds
            switch grid.method {
            case .upright:
                turn = nil
                axes = grid.frame * (1 / grid.scale)
                shift = SIMD2(repeating: 0.5 - 0.5 / grid.scale)
                firstSource = .halved(grid.halvings)
                secondSource = firstSource
                first = level(firstSource, grid.halved)
                second = first
            case .turned(let quarters, let rest):
                axes = grid.frame
                shift = SIMD2(repeating: -0.5)
                let size = grid.size
                // A large result is read through its weights instead of being stored.
                let enlarges = grid.scale > 1 && size.width * size.height > 1 << 20
                turn = PatternFillTurn(grid, quarters: quarters, rest: rest, enlarges: enlarges)
                firstSource = enlarges ? .halved(0)
                    : .turned(halvings: grid.halvings, size: size, scale: grid.scale, quarters: quarters)
                secondSource = enlarges ? .taps(size: size, scale: grid.scale) : firstSource
                let turned = quarters % 2 == 0 ? size : IntSize(width: size.height, height: size.width)
                first = level(firstSource, enlarges ? grid.halved : turned)
                second = enlarges ? pixels.level(secondSource) : first
            }
            period = SIMD2(Float(first.size.width), Float(first.size.height))
            return
        }
        let inverse = fill.inverse
        let levels = pixels.levels
        period = SIMD2(Float(fill.pattern.width), Float(fill.pattern.height))
        axes = inverse
        shift = .zero
        offset = fill.offset
        turn = nil
        bounds = .float

        // The longest axis of what one sample covers gives a conservative mip level.
        let a = simd_length_squared(inverse.columns.0), b = simd_length_squared(inverse.columns.1)
        let cross = simd_dot(inverse.columns.0, inverse.columns.1)
        let stretch = sqrt((a + b + hypot(a - b, 2 * cross)) * 0.5)
        let lod = clamp(log2(max(1, Double(footprint) / Double(min(block, 8))) * stretch), 0, Double(levels.count - 1))
        let index = Int(lod)
        firstSource = .pyramid(index)
        secondSource = .pyramid(min(index + 1, levels.count - 1))
        first = levels[index]
        second = levels[min(index + 1, levels.count - 1)]
        mix = Float(lod - Double(index))
    }

    package func phase(at point: SIMD2<Double>) -> SIMD2<Float> {
        let uv = axes * (point - offset) + shift
        let size = SIMD2<Double>(period)
        return SIMD2<Float>(uv - (uv / size).rounded(.down) * size)
    }

    /// The whole pixel at `center` from the pattern's origin, before `turn`.
    package func gridPixel(at center: SIMD2<Double>) -> SIMD2<Int64> {
        let point = (axes * (center - offset) + shift).rounded(.toNearestOrAwayFromZero)
        return SIMD2(Int64(point.x), Int64(point.y))
    }

    package func pixel(at point: IntPoint) -> SIMD4<Float> {
        pixel(at: SIMD2(Double(point.x) + 0.5, Double(point.y) + 0.5))
    }

    package func clipEdges(relativeTo origin: SIMD2<Double>) -> [SIMD4<Float>] {
        guard let domain else { return [] }
        // Store each directed edge as its start and its delta, relative to the tile origin.
        return domain.indices.map { index in
            let start = SIMD2<Float>(domain[index] - origin)
            let delta = SIMD2<Float>(domain[(index + 1) % 4] - domain[index])
            return SIMD4(start.x, start.y, delta.x, delta.y)
        }
    }

    /// The same cells as a serial thumbnail, in disjoint rows. Bound the workers even when a
    /// small thumbnail needs many full-resolution samples for each pixel.
    package func thumbnailSamples(size: IntSize, step: SIMD2<Double>) -> [SIMD4<Float>] {
        var result = [SIMD4<Float>](repeating: .zero, count: size.area)
        let lanes = block >= 4 && size.area >= 1024 ? min(4, size.height) : 1
        result.withUnsafeMutableBufferPointer { output in
            nonisolated(unsafe) let output = output
            for start in stride(from: 0, to: size.height, by: 8) {
                if Task.isCancelled { return }
                let end = min(start + 8, size.height)
                @Sendable func draw(_ lane: Int) {
                    for y in stride(from: start + lane, to: end, by: lanes) {
                        for x in 0..<size.width {
                            let center = SIMD2(Double(x) + 0.5, Double(y) + 0.5) * step
                            output[y * size.width + x] = pixel(at: center)
                        }
                    }
                }
                if lanes == 1 { draw(0) } else { DispatchQueue.concurrentPerform(iterations: lanes, execute: draw) }
            }
        }
        return result
    }

    /// The color of a full cell at `center`.
    package func pixel(at center: SIMD2<Double>) -> SIMD4<Float> {
        pixel(at: center, corner: (center - Double(block) / 2).rounded(.down), size: IntSize(width: block, height: block))
    }

    /// The color of a cell of which only `area` is on the canvas.
    package func pixel(over area: IntRect) -> SIMD4<Float> {
        pixel(at: SIMD2(Double(area.minX + area.maxX), Double(area.minY + area.maxY)) / 2,
              corner: SIMD2(Double(area.minX), Double(area.minY)), size: area.size)
    }

    private func pixel(at center: SIMD2<Double>, corner: SIMD2<Double>, size: IntSize) -> SIMD4<Float> {
        if let domain {
            var signs: UInt8 = 0
            for index in domain.indices {
                let start = domain[index]
                let d = domain[(index + 1) % 4] - start
                let p = center - start
                let cross = d.x * p.y - d.y * p.x
                if cross < 0 { signs |= 1 }
                if cross > 0 { signs |= 2 }
            }
            guard signs != 3 else { return .zero }
        }
        guard block > 1 else { return drawn(at: center) }
        // Matches pattern_pixel. A side of up to 8 pixels counts each one, and a longer one 8 that are spread evenly.
        let columns = min(size.width, 8), rows = min(size.height, 8)
        func place(_ index: Int, _ jitter: Int, _ length: Int) -> Double {
            let reach = max(length, 8), start = (index * reach) >> 3
            return Double(start + ((jitter & 65535) * (((index + 1) * reach) >> 3 - start)) >> 16) + 0.5
        }
        var sum = SIMD4<Float>.zero
        for j in 0..<rows {
            for i in 0..<columns {
                sum += drawn(at: corner + SIMD2(place(i, 49472 * i + 37345 * j, size.width),
                                                place(j, 37345 * i + 49472 * j, size.height)))
            }
        }
        return sum / Float(columns * rows)
    }

    /// One pixel of the full view.
    private func drawn(at center: SIMD2<Double>) -> SIMD4<Float> {
        if let turn {
            // Whole pixels only. A thumbnail can ask for a point between them.
            let pixel = gridPixel(at: center.rounded(.down) + 0.5)
            let quarters = Int(turn.quarters)
            guard turn.enlarges else {
                return turn.pixel(pixel, bounded: bounds.apply) { first.pixels[$1 * first.size.width + $0] }
            }
            let size = quarters % 2 == 0 ? IntSize(width: Int(turn.size.x), height: Int(turn.size.y))
                : IntSize(width: Int(turn.size.y), height: Int(turn.size.x))
            return turn.pixel(pixel, bounded: bounds.apply) {
                first.enlarged(PatternFillLevel.upright($0, $1, in: size, quarters: quarters), width: size.width,
                               taps: second, bounds: bounds)
            }
        }
        let uv = phase(at: center)
        let a = first.sample(uv, period: period)
        if bounds == .codes { return bounds.apply(a) }
        return mix == 0 ? a : a * (1 - mix) + second.sample(uv, period: period) * mix
    }
}

extension PatternFill {
    package func mappingColors(to format: PixelFormat, _ convert: (RGBA) throws -> RGBA) rethrows -> Self {
        guard isValid else { return self }
        let converted = try pattern.mappingFillColors(to: format, convert)
        return Self(storage: PatternFillPixels(converted), placement: placement)
    }

    package func converted(to format: PixelFormat) -> Self {
        guard pattern.fillFormat != format else { return self }
        return mappingColors(to: format) { $0 }
    }
}

extension Layer {
    @discardableResult
    package mutating func mapPatternFill(by transform: CGAffineTransform, linkedOnly: Bool = false) -> Bool {
        guard case .patternFill(let fill) = content, !linkedOnly || fill.linkWithLayer else { return true }
        let mapped = fill.applying(transform)
        guard mapped.isValid else { return false }
        content = .patternFill(mapped)
        return true
    }
}

extension Layer {
    @discardableResult
    package mutating func mapPatternOverlay(by transform: CGAffineTransform, linkedOnly: Bool = false) -> Bool {
        guard let overlay = style?.patternOverlay, !linkedOnly || overlay.linkWithLayer else { return true }
        let mapped = overlay.fill.applying(transform)
        guard mapped.isValid else { return false }
        style?.patternOverlay?.fill = mapped
        return true
    }
}
