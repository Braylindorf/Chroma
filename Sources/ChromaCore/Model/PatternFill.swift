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
        let origin = CGPoint(x: offset.x, y: offset.y).applying(transform)
        result.offset = SIMD2(Double(origin.x), Double(origin.y))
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

    package func sampler(footprint: Int = 1) -> PatternFillSampler {
        PatternFillSampler(fill: self, footprint: footprint)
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
    private let pyramid = Mutex<[PatternFillLevel]?>(nil)

    package static func validSize(_ size: IntSize) -> Bool {
        (1...16384).contains(size.width) && (1...16384).contains(size.height)
            && size.width * size.height <= 4_194_304
    }

    package init(_ pattern: Pattern) {
        self.pattern = pattern
        isValid = Self.validSize(pattern.size) && pattern.hasValidFillPlanes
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
}

package struct PatternFillLevel: Sendable {
    package let size: IntSize
    package let pixels: [SIMD4<Float>]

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
    package let period: SIMD2<Float>
    package let first: PatternFillLevel
    package let second: PatternFillLevel
    package let levelIndex: Int
    private let domain: [SIMD2<Double>]?
    package let mix: Float

    fileprivate init(fill: PatternFill, footprint: Int) {
        let inverse = fill.inverse
        let levels = fill.storage.levels
        period = SIMD2(Float(fill.pattern.width), Float(fill.pattern.height))
        axes = inverse
        offset = fill.offset
        domain = fill.placement.domain

        // Use the longest axis of the mapped footprint for a conservative mip level.
        let a = simd_length_squared(inverse.columns.0), b = simd_length_squared(inverse.columns.1)
        let cross = simd_dot(inverse.columns.0, inverse.columns.1)
        let stretch = sqrt((a + b + hypot(a - b, 2 * cross)) * 0.5)
        let lod = clamp(log2(Double(footprint) * stretch), 0, Double(levels.count - 1))
        levelIndex = Int(lod)
        first = levels[levelIndex]
        second = levels[min(levelIndex + 1, levels.count - 1)]
        mix = Float(lod - Double(levelIndex))
    }

    package func phase(at point: SIMD2<Double>) -> SIMD2<Float> {
        let uv = axes * (point - offset)
        let size = SIMD2<Double>(period)
        return SIMD2<Float>(uv - (uv / size).rounded(.down) * size)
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

    package func pixel(at center: SIMD2<Double>) -> SIMD4<Float> {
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
        let uv = phase(at: center)
        let a = first.sample(uv, period: period)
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
