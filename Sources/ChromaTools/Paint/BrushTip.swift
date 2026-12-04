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

/// The set angle and roundness with the pen's tilt applied. Tilt changes them in whole degrees and percents, so dabs
/// under a steady pen share a kernel. A mouse, an upright pen and a brush without tilt dynamics get the set values.
struct BrushTipPose: Equatable {
    /// Degrees added to the set angle, at most a quarter turn: an ellipse looks the same half a turn on.
    private(set) var turn: Int8 = 0
    /// Percent taken off the set roundness.
    private(set) var flattening: Int8 = 0
    let angle: Double
    let roundness: Double

    /// How far a pen leans before the tip points exactly where it leans. Closer to upright the tip is still on its way
    /// there from the set angle, because an upright pen's direction is only noise.
    private static let fullTurnLean = 0.25
    /// What is left of the set roundness under a pen leaning as far as it can.
    private static let leastRoundness = 0.1

    init(_ settings: BrushSettings, tilt: CGPoint) {
        if settings.tiltControlsAngle || settings.tiltControlsRoundness, tilt.length.isFinite {
            let lean = min(Double(tilt.length), 1)
            if settings.tiltControlsAngle {
                let direction = atan2(Double(tilt.y), Double(tilt.x)) * 180 / .pi
                let t = min(lean / Self.fullTurnLean, 1)
                let degrees = (direction - settings.angle).remainder(dividingBy: 180) * (t * t * (3 - 2 * t))
                if degrees.isFinite { turn = Int8(degrees.rounded()) }
            }
            if settings.tiltControlsRoundness {
                flattening = Int8((lean * (1 - Self.leastRoundness) * 100).rounded())
            }
        }
        angle = settings.angle + Double(turn)
        roundness = clamp(settings.roundness * (1 - Double(flattening) / 100), 0.01, 1)
    }
}

/// Quantize position and diameter to quarter pixels, sharing masks among dabs
/// of the same size, subpixel phase and pose. Very large dabs evaluate the same tip in place.
struct BrushTipCache {
    let settings: BrushSettings
    let shape: BrushTipShape
    private var kernels: [Key: BrushFootprint] = [:]
    private(set) var cachedPixels = 0
    static let budget = 1_048_576

    /// One word, because every dab hashes it.
    private struct Key: Hashable {
        private let bits: UInt64

        init(size: Int, phaseX: Int, phaseY: Int, pose: BrushTipPose) {
            bits = UInt64(UInt32(truncatingIfNeeded: size)) << 32 | UInt64(UInt8(truncatingIfNeeded: phaseX)) << 24
                | UInt64(UInt8(truncatingIfNeeded: phaseY)) << 16 | UInt64(UInt8(bitPattern: pose.turn)) << 8
                | UInt64(UInt8(bitPattern: pose.flattening))
        }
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
        let phaseX = x - anchorX * 4, phaseY = y - anchorY * 4
        let pose = BrushTipPose(settings, tilt: sample.tilt)
        let key = Key(size: size, phaseX: phaseX, phaseY: phaseY, pose: pose)
        if let tip = kernels[key] {
            return BrushFootprint(rect: tip.rect.offsetBy(dx: anchorX, dy: anchorY), kernel: tip.kernel, mask: tip.mask)
        }
        let angle = Float(pose.angle.truncatingRemainder(dividingBy: 360) * .pi / 180)
        let radius = Float(size) / 8
        let short = shape == .square ? radius : radius * Float(pose.roundness)
        let cs = cos(angle), sn = sin(angle)
        let rx = shape == .square ? abs(cs) * radius + abs(sn) * short
            : hypot(cs * radius, sn * short)
        let ry = shape == .square ? abs(sn) * radius + abs(cs) * short
            : hypot(sn * radius, cs * short)
        let cx = Float(phaseX) / 4, cy = Float(phaseY) / 4
        let rect = IntRect(enclosing: CGRect(x: CGFloat(cx - rx - 0.5), y: CGFloat(cy - ry - 0.5),
                                             width: CGFloat(2 * rx + 1), height: CGFloat(2 * ry + 1)))
        let kernel = BrushKernel(shape: shape, radius: radius, shortRadius: short,
                                 cosine: cs, sine: sn, hardness: Float(clamp(settings.hardness, 0, 1)),
                                 centerX: cx - Float(rect.x), centerY: cy - Float(rect.y))
        var weights: [Float]?
        if rect.area <= Self.budget / 4 {
            if cachedPixels + rect.area > Self.budget {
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

extension PaintOptions {
    /// What `tool` paints with. Settings its tip can't use are at the values it paints with.
    func tip(for tool: ToolID) -> (settings: BrushSettings, shape: BrushTipShape) {
        switch tool {
        case .pencil:
            var pencil = pencil
            pencil.hardness = 1
            return (pencil, .aliased)
        case .eraser:
            var eraser = eraser
            switch eraserMode {
            case .brush: return (eraser, .ellipse)
            case .pencil:
                eraser.hardness = 1
                return (eraser, .aliased)
            case .block:
                eraser.hardness = 1
                eraser.angle = 0
                eraser.tiltControlsAngle = false
                eraser.tiltControlsRoundness = false
                return (eraser, .square)
            }
        case .mixerBrush: return (mixerBrush.brush, .ellipse)
        case .cloneStamp: return (cloneStamp, .ellipse)
        case .spotHealing: return (healing, .ellipse)
        case .healingBrush: return (healingBrush, .ellipse)
        case .patternStamp: return (patternStamp, .ellipse)
        case .colorReplacement: return (colorReplacement.brush, .ellipse)
        case .backgroundEraser: return (backgroundEraser.brush, .ellipse)
        case .blur, .sharpen, .smudge: return (retouch, .ellipse)
        case .dodge, .burn, .sponge: return (toning, .ellipse)
        default: return (brush, .ellipse)
        }
    }

    /// Plate strokes use normal ink deposition. Mask strokes use the ordinary tip settings.
    func inkTip(for tool: ToolID) -> (settings: BrushSettings, shape: BrushTipShape) {
        var tip = tip(for: tool)
        tip.settings.blendMode = .normal
        tip.settings.airbrush = false
        return tip
    }

    /// Why the angle, the roundness and the pen's tilt do nothing to `tool`'s tip. Nil when they shape it.
    public func tipShapeUnavailableReason(for tool: ToolID) -> String? {
        let (settings, shape) = tip(for: tool)
        switch shape {
        case .ellipse: return nil
        case .square: return "The Block eraser is always an upright square."
        case .aliased: return settings.diameter <= 1 ? "A 1 px hard tip is always a single pixel." : nil
        }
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
