import CoreGraphics
import Foundation
import simd

/// A live fill in the document's working color space.
public struct GradientFill: Codable, Hashable, Sendable {
    public var gradient: Gradient
    public var style: GradientStyle {
        didSet {
            if oldValue != style, usesCoverageDrawing == true { reflectedAngle = style == .angle }
            if style != .linear { usesPixelLine = nil }
        }
    }
    /// Degrees counterclockwise from the right in document space.
    public var angle: Double
    public var scale: Double
    public var reverse: Bool
    public var dither: Bool
    /// Center displacement as fractions of the reference width and height (positive right and down).
    public var offset: SIMD2<Double>
    /// Use the intersection of any enabled finite masks as the reference frame.
    /// The canvas is the reference when the masks have no finite bounds.
    public var alignWithLayer: Bool
    /// Reflection changes the winding of an angle gradient.
    package var reflectedAngle = false
    package var usesCoverageDrawing: Bool? = true
    /// A PSD linear gradient has two pixel endpoints. Native gradients span the projected frame.
    package var usesPixelLine: Bool?

    package var usesPixelAxis: Bool { style == .linear ? usesPixelLine == true : usesCoverageDrawing == true }

    /// The axis meets the first edge of the frame. At full size its two pixel
    /// indices are snapped separately. Scaling quantizes the displacement.
    package static func pixelAxis(size: SIMD2<Float>, direction: SIMD2<Float>, scale: Float) -> SIMD2<Float> {
        pixelGeometry(size: size, direction: direction, scale: scale, linear: false).axis
    }

    /// Resolve the handles in frame coordinates before either sampler draws the ramp.
    package static func pixelGeometry(size: SIMD2<Float>, direction: SIMD2<Float>, scale: Float,
                                      linear: Bool) -> (axis: SIMD2<Float>, center: SIMD2<Float>) {
        let half = simd_max(size * 0.5, SIMD2(repeating: 0.5))
        let extent = half / simd_max(simd_abs(direction), SIMD2(repeating: 1e-12))
        let vector = direction * (min(extent.x, extent.y) * scale)
        func snapped(_ raw: SIMD2<Float>) -> SIMD2<Float> {
            // Suppress trigonometric roundoff at an exact pixel boundary.
            let nearest = raw.rounded(.toNearestOrAwayFromZero)
            return raw.replacing(with: nearest, where: simd_abs(raw - nearest) .<= half * (scale * 2 * Float.ulpOfOne))
        }
        let center = half.rounded(.down)
        if scale == 1 {
            let end = snapped(half + vector).rounded(.down)
            if linear {
                // Snapping opposite ends independently can shift the midpoint by half a pixel.
                let start = snapped(half - vector).rounded(.down)
                return ((end - start) * 0.5, (end + start) * 0.5 + 0.5)
            }
            return (end == center ? vector : end - center, center + 0.5)
        }
        let axis = snapped(vector).rounded(.towardZero)
        return (axis == .zero ? vector : axis, center + 0.5)
    }

    public init(gradient: Gradient = .blackWhite, style: GradientStyle = .linear, angle: Double = 90,
                scale: Double = 1, reverse: Bool = false, dither: Bool = false,
                offset: SIMD2<Double> = .zero, alignWithLayer: Bool = true) {
        self.gradient = gradient
        self.style = style
        self.angle = angle
        self.scale = scale
        self.reverse = reverse
        self.dither = dither
        self.offset = offset
        self.alignWithLayer = alignWithLayer
        self.reflectedAngle = style == .angle
    }

    private enum CodingKeys: String, CodingKey {
        case gradient, style, angle, scale, reverse, dither, offset, alignWithLayer, reflectedAngle, usesCoverageDrawing, usesPixelLine
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(gradient: try fields.decode(Gradient.self, forKey: .gradient),
                  style: try fields.decode(GradientStyle.self, forKey: .style),
                  angle: try fields.decode(Double.self, forKey: .angle),
                  scale: try fields.decode(Double.self, forKey: .scale),
                  reverse: try fields.decode(Bool.self, forKey: .reverse),
                  dither: try fields.decode(Bool.self, forKey: .dither),
                  offset: try fields.decode(SIMD2<Double>.self, forKey: .offset),
                  alignWithLayer: try fields.decode(Bool.self, forKey: .alignWithLayer))
        reflectedAngle = try fields.decodeIfPresent(Bool.self, forKey: .reflectedAngle) ?? false
        usesCoverageDrawing = try fields.decodeIfPresent(Bool.self, forKey: .usesCoverageDrawing)
        usesPixelLine = try fields.decodeIfPresent(Bool.self, forKey: .usesPixelLine)
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid gradient fill"))
        }
    }

    package var isValid: Bool {
        angle.isFinite && (0.000001...1_000_000).contains(scale)
            && abs(offset.x) <= 1_000_000 && abs(offset.y) <= 1_000_000
            && (1...16_384).contains(gradient.stops.count)
            && gradient.stops.allSatisfy { stop in
                (0...1).contains(stop.location) && (0...1).contains(stop.midpoint)
                    && (0...1).contains(stop.color.a)
                    && stop.color.r.isFinite && stop.color.g.isFinite && stop.color.b.isFinite
            }
    }

    package func mappingColors(_ convert: (RGBA) throws -> RGBA) rethrows -> Self {
        var result = self
        result.gradient = try gradient.mappingColors(convert)
        return result
    }

    /// `movedMask` is where a transform preview draws the layer mask.
    package func bounds(in canvas: IntRect, for layer: Layer, movedMask: IntRect? = nil) -> IntRect {
        guard alignWithLayer else { return canvas }
        var bounds = canvas
        if let pixel = layer.mask, pixel.isEnabled, pixel.defaultValue == 0 {
            bounds = bounds.intersection(movedMask ?? pixel.bounds.offset(by: pixel.origin))
        }
        if let vector = layer.vectorMask, vector.affectsCoverage, !vector.isInverted {
            bounds = bounds.intersection(vector.bounds)
        }
        return bounds.isEmpty ? canvas : bounds
    }

    package var direction: SIMD2<Float> {
        let radians = (angle.isFinite ? angle.truncatingRemainder(dividingBy: 360) : 0) * (.pi / 180)
        return SIMD2(Float(cos(radians)), Float(-sin(radians)))
    }

    package func ditherSeed(for layer: LayerID) -> UInt32 {
        // Match the gradient overlay's noise stream.
        BlendMath.dissolveSeed(layer) ^ (UInt32(6) &* 0x9e3779b9)
    }

    package var styleIndex: Int32 { Int32(GradientStyle.allCases.firstIndex(of: style) ?? 0) }

    /// Samples the same Float32 lookup table and coordinate convention as the layer-style shader.
    package func sampler(in canvas: IntRect, for layer: Layer) -> GradientFillSampler {
        GradientFillSampler(fill: self, bounds: bounds(in: canvas, for: layer), layer: layer.id)
    }

    package func covers(_ point: IntPoint, in canvas: IntRect, for layer: Layer) -> Bool {
        guard canvas.contains(point), gradient.stops.contains(where: { $0.color.a > 0 }) else { return false }
        if gradient.stops.allSatisfy({ $0.color.a > 0 }) { return true }
        let coordinate = GradientFillCoordinate(fill: self, bounds: bounds(in: canvas, for: layer), layer: layer.id)
        let index = coordinate.index(at: point)
        let low = Int(index)
        let stops = gradient.stops.sorted { $0.location < $1.location }
        let first = gradient.sample(at: Float(low) / 255, sortedStops: stops).a
        return first > 0 || (index > Float(low) && gradient.sample(at: Float(low + 1) / 255, sortedStops: stops).a > 0)
    }

    /// Bakes the fill before operations that require a finite raster. Layer masks stay separate.
    package func raster(in region: IntRect, referenceCanvas: IntRect? = nil, for layer: Layer,
                        format: PixelFormat, applying coverage: LayerCoverage? = nil) -> RasterContent {
        let sampler = sampler(in: referenceCanvas ?? region, for: layer)
        var raster = RasterContent(format: format)
        let coords = TiledSurface.tileCoords(covering: region)
        _ = raster.surface.editIndependentTiles(at: coords, lanes: min(4, max(1, coords.count / 4))) { coord, bytes in
            let tile = TiledSurface.tileRect(coord)
            let region = region.intersection(tile)
            let mask = coverage.map { MaskBakeTile($0, in: region, word: format == .rgba16u || format == .rgba32f) }
            var hasPixels = false
            for y in region.minY..<region.maxY {
                for x in region.minX..<region.maxX {
                    let point = IntPoint(x: x, y: y)
                    let weight = mask?.value(at: point) ?? 1
                    let color = sampler.color(at: point)
                    let alpha = color.a * weight
                    let index = (y - tile.y) * Tile.size + x - tile.x
                    if format == .rgba16u {
                        let words = SIMD4(Exact16.quantize(color.r), Exact16.quantize(color.g),
                                          Exact16.quantize(color.b), Exact16.quantize(alpha))
                        bytes.storeBytes(of: words, toByteOffset: index * 8, as: SIMD4<UInt16>.self)
                        hasPixels = hasPixels || words != .zero
                    } else if alpha > 0 {
                        PixelConversion.write(color.withAlpha(alpha).premultiplied, to: bytes, at: index, format: format)
                        hasPixels = true
                    }
                }
            }
            return hasPixels
        }
        return raster
    }
}

private struct GradientFillCoordinate: Sendable {
    private let center: SIMD2<Float>
    private let axis: SIMD2<Float>
    private let radius: SIMD2<Float>
    private let radialRadius: Float
    private let scale: Float
    private let style: GradientStyle
    private let reverse: Bool
    private let reflectedAngle: Bool
    private let pixelAxis: Bool
    private let dither: Bool
    private let seed: UInt32

    init(fill: GradientFill, bounds: IntRect, layer: LayerID) {
        let size = SIMD2(Float(bounds.width), Float(bounds.height))
        let origin = SIMD2(Float(bounds.x), Float(bounds.y))
        let offset = SIMD2<Float>(fill.offset)
        let halfSize = simd_max(size * 0.5, SIMD2(repeating: 0.5))
        pixelAxis = fill.usesPixelAxis
        if pixelAxis {
            let geometry = GradientFill.pixelGeometry(size: size, direction: fill.direction,
                                                     scale: Float(max(0.000001, fill.scale)), linear: fill.style == .linear)
            center = origin + geometry.center + size * offset
            axis = geometry.axis
            radius = SIMD2(repeating: simd_length_squared(axis))
            radialRadius = simd_length(axis)
            scale = 1
        } else {
            center = origin + size * (0.5 + offset)
            axis = fill.direction
            let absolute = simd_abs(axis)
            scale = Float(max(0.000001, fill.scale))
            radius = simd_max(SIMD2(simd_dot(absolute, halfSize), simd_dot(SIMD2(absolute.y, absolute.x), halfSize)) * scale,
                              SIMD2(repeating: 0.001))
            radialRadius = max(halfSize.x, halfSize.y) * scale
        }
        style = fill.style
        reverse = fill.reverse
        reflectedAngle = fill.reflectedAngle
        dither = fill.dither
        seed = fill.ditherSeed(for: layer)
    }

    func index(at point: IntPoint) -> Float {
        var delta = SIMD2(Float(point.x) + 0.5, Float(point.y) + 0.5) - center
        if pixelAxis && style == .angle && delta == .zero { delta = SIMD2(1, 0) }
        let x = simd_dot(delta, axis), y = simd_dot(delta, SIMD2(-axis.y, axis.x))
        var t: Float
        switch style {
        case .linear: t = 0.5 + 0.5 * x / radius.x
        case .radial: t = simd_length(delta) / radialRadius
        case .angle:
            let a = atan2(reflectedAngle ? y : -y, x) / (2 * .pi) + 1
            t = (a - floor(a)) / scale
        case .reflected: t = abs(x) / radius.x
        case .diamond: t = (abs(x) + abs(y)) / max(radius.x, radius.y)
        }
        if reverse { t = 1 - t }
        if dither { t += (BlendMath.dissolveNoise(at: point, seed: seed) - 0.5) / 255 }
        return clamp(t, 0, 1) * 255
    }
}

package struct GradientFillSampler: Sendable {
    private let coordinate: GradientFillCoordinate
    private let ramp: [RGBA]

    init(fill: GradientFill, bounds: IntRect, layer: LayerID) {
        coordinate = GradientFillCoordinate(fill: fill, bounds: bounds, layer: layer)
        ramp = fill.gradient.lut()
    }

    package func color(at point: IntPoint) -> RGBA {
        let index = coordinate.index(at: point)
        let low = Int(index)
        let a = ramp[low].simd, b = ramp[min(low + 1, 255)].simd
        return RGBA(a + (b - a) * (index - Float(low)))
    }
}
