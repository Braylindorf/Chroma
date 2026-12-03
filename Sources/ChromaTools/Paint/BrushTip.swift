import ChromaCore
import CoreGraphics

enum BrushTipShape: Sendable {
    case ellipse, square, aliased
}

struct BrushFootprint: Sendable {
    let rect: IntRect
    let kernel: BrushKernel
    let mask: [Float]?

    @inline(__always)
    func weight(_ x: Int, _ y: Int) -> Float {
        let u = x - rect.x, v = y - rect.y
        if let mask { return mask[v * rect.width + u] }
        return kernel.weight(u, v)
    }
}

/// Quantize position and diameter to quarter pixels, sharing masks among dabs
/// of the same size and subpixel phase. Very large dabs evaluate the same tip in place.
struct BrushTipCache {
    let settings: BrushSettings
    let shape: BrushTipShape
    private var kernels: [Key: BrushFootprint] = [:]
    private var cachedPixels = 0
    private let budget = 1_048_576

    private struct Key: Hashable {
        let size: Int
        let phaseX: Int
        let phaseY: Int
    }

    init(settings: BrushSettings, shape: BrushTipShape) {
        self.settings = settings
        self.shape = shape
    }

    mutating func footprint(_ sample: BrushSample) -> BrushFootprint {
        let size = Int((BrushPath.diameter(settings, sample) * 4).rounded())
        let x = shape == .aliased ? sample.position.intPoint.x * 4 + 2 : Int((sample.position.x * 4).rounded())
        let y = shape == .aliased ? sample.position.intPoint.y * 4 + 2 : Int((sample.position.y * 4).rounded())
        let anchorX = floorDiv(x, 4), anchorY = floorDiv(y, 4)
        let key = Key(size: size, phaseX: x - anchorX * 4, phaseY: y - anchorY * 4)
        if let tip = kernels[key] {
            return BrushFootprint(rect: tip.rect.offsetBy(dx: anchorX, dy: anchorY), kernel: tip.kernel, mask: tip.mask)
        }
        let angle = Float(settings.angle.truncatingRemainder(dividingBy: 360) * .pi / 180)
        let radius = Float(size) / 8
        let short = shape == .square ? radius : radius * Float(clamp(settings.roundness, 0.01, 1))
        let cs = cos(angle), sn = sin(angle)
        let rx = shape == .square ? abs(cs) * radius + abs(sn) * short
            : hypot(cs * radius, sn * short)
        let ry = shape == .square ? abs(sn) * radius + abs(cs) * short
            : hypot(sn * radius, cs * short)
        let cx = Float(key.phaseX) / 4, cy = Float(key.phaseY) / 4
        let rect = IntRect(enclosing: CGRect(x: CGFloat(cx - rx - 0.5), y: CGFloat(cy - ry - 0.5),
                                             width: CGFloat(2 * rx + 1), height: CGFloat(2 * ry + 1)))
        let kernel = BrushKernel(shape: shape, radius: radius, shortRadius: short,
                                 cosine: cs, sine: sn, hardness: Float(clamp(settings.hardness, 0, 1)),
                                 centerX: cx - Float(rect.x), centerY: cy - Float(rect.y))
        var weights: [Float]?
        if rect.area <= budget / 4 {
            if cachedPixels + rect.area > budget {
                kernels.removeAll(keepingCapacity: true)
                cachedPixels = 0
            }
            weights = Array(unsafeUninitializedCapacity: rect.area) { buffer, count in
                for y in 0..<rect.height {
                    for x in 0..<rect.width { buffer[y * rect.width + x] = kernel.weight(x, y) }
                }
                count = rect.area
            }
            cachedPixels += rect.area
            kernels[key] = BrushFootprint(rect: rect, kernel: kernel, mask: weights)
        }
        return BrushFootprint(rect: rect.offsetBy(dx: anchorX, dy: anchorY), kernel: kernel, mask: weights)
    }
}

struct BrushKernel: Sendable {
    let shape: BrushTipShape
    let radius: Float
    let shortRadius: Float
    let cosine: Float
    let sine: Float
    let hardness: Float
    let centerX: Float
    let centerY: Float

    @inline(__always)
    func weight(_ x: Int, _ y: Int) -> Float {
        let dx = Float(x) + 0.5 - centerX
        let dy = Float(y) + 0.5 - centerY
        if shape == .aliased {
            if radius <= 0.5 { return dx == 0 && dy == 0 ? 1 : 0 }
            return distance(dx, dy) <= 1 ? 1 : 0
        }
        if shortRadius < 2 {
            var sum: Float = 0
            for row in 0..<4 {
                for column in 0..<4 {
                    let u = dx + (Float(column) - 1.5) / 4
                    let v = dy + (Float(row) - 1.5) / 4
                    sum += falloff(distance(u, v))
                }
            }
            return sum / 16
        }
        let u = (cosine * dx + sine * dy) / radius
        let v = (cosine * dy - sine * dx) / shortRadius
        let d = shape == .square ? max(abs(u), abs(v)) : (u * u + v * v).squareRoot()
        if abs(1 - d) * shortRadius >= 0.5 { return falloff(d) }

        // Scale the edge feather using the local normal, so a hard, narrow
        // ellipse has the same pixel-wide antialiasing at both ends.
        let pixelsPerRadius: Float
        if shape == .square {
            pixelsPerRadius = abs(u) > abs(v) ? radius : shortRadius
        } else {
            pixelsPerRadius = d / hypot(u / radius, v / shortRadius)
        }
        let edge = clamp(0.5 + (1 - d) * pixelsPerRadius, 0, 1)
        return edge * falloff(min(d, 1 - 0.5 / pixelsPerRadius))
    }

    @inline(__always)
    private func distance(_ dx: Float, _ dy: Float) -> Float {
        let u = (cosine * dx + sine * dy) / radius
        let v = (cosine * dy - sine * dx) / shortRadius
        return shape == .square ? max(abs(u), abs(v)) : (u * u + v * v).squareRoot()
    }

    @inline(__always)
    private func falloff(_ d: Float) -> Float {
        if d <= hardness { return 1 }
        if d >= 1 { return 0 }
        let t = (1 - d) / (1 - hardness)
        return t * t * (3 - 2 * t)
    }
}
