import ChromaCore
import CoreGraphics

/// Pictures of a brush's tip and of a short stroke with it, made of the dabs the tool paints. Two brushes that look
/// alike are equal, so a view can skip redrawing.
public struct BrushPreview: Equatable, Sendable {
    private let settings: BrushSettings
    private let shape: BrushTipShape

    public init(_ options: PaintOptions, tool: ToolID) {
        let (tip, shape) = options.tip(for: tool)
        self.shape = shape
        var settings = BrushSettings(diameter: 1, hardness: tip.hardness, spacing: tip.spacing)
        settings.angle = tip.angle
        settings.roundness = tip.roundness
        // Hard-pixel tips show their pixels, so only their size changes the picture.
        if shape == .aliased { settings.diameter = tip.diameter }
        self.settings = settings
    }

    /// Coverage of one dab in the middle of a square, its diameter one pixel short of each side.
    public func tip(side: Int) -> GrayBuffer {
        draw(IntSize(width: side, height: side), diameter: Double(side - 2)) { $0 == 0 ? .zero : nil }
    }

    /// Coverage of a wave from one end to the other, painted at full flow with a tip of `diameter` pixels.
    public func stroke(size: IntSize, diameter: Double) -> GrayBuffer {
        let run = max(Double(size.width) - diameter - 2, 0), rise = max(Double(size.height) - diameter - 2, 0) / 2
        let steps = 48
        return draw(size, diameter: diameter) { step in
            guard step <= steps else { return nil }
            let t = Double(step) / Double(steps)
            return CGPoint(x: (t - 0.5) * run, y: -sin(t * 2 * .pi) * rise)
        }
    }

    /// Paints along `points`, measured from the middle. A hard-pixel tip smaller than `diameter` is painted at its
    /// real size and magnified without smoothing.
    private func draw(_ size: IntSize, diameter: Double, points: (Int) -> CGPoint?) -> GrayBuffer {
        var picture = GrayBuffer(size: size)
        guard size.width > 0, size.height > 0, diameter >= 1 else { return picture }
        var brush = settings
        brush.diameter = shape == .aliased ? clamp(brush.diameter, 1, diameter) : diameter
        let scale = diameter / brush.diameter
        let canvas = IntSize(width: Int((Double(size.width) / scale).rounded(.up)) + 1,
                             height: Int((Double(size.height) / scale).rounded(.up)) + 1)
        // Hard-pixel dabs sit on pixel centers.
        let middle = scale == 1 ? CGPoint(x: Double(size.width) / 2, y: Double(size.height) / 2)
            : CGPoint(x: Double(canvas.width / 2) + 0.5, y: Double(canvas.height / 2) + 0.5)

        var dabs: [BrushSample] = []
        var path: BrushPath?
        var step = 0
        while let point = points(step) {
            let sample = BrushSample(ToolEvent(location: middle + point * (1 / scale)))
            if path == nil {
                path = BrushPath(start: sample, settings: brush)
                dabs.append(sample)
            } else {
                path?.accept(.pathLine(sample), shape: shape, into: &dabs)
            }
            step += 1
        }

        var coverage = [Float](repeating: 0, count: canvas.width * canvas.height)
        var tips = BrushTipCache(settings: brush, shape: shape)
        for dab in dabs {
            let tip = tips.footprint(dab)
            let area = tip.rect.intersection(IntRect(size: canvas))
            guard !area.isEmpty else { continue }
            for y in area.minY..<area.maxY {
                for x in area.minX..<area.maxX {
                    let i = y * canvas.width + x
                    coverage[i] += (1 - coverage[i]) * tip.weight(x, y)
                }
            }
        }
        for y in 0..<size.height {
            let v = Int(((Double(y) + 0.5 - Double(size.height) / 2) / scale + middle.y).rounded(.down))
            guard (0..<canvas.height).contains(v) else { continue }
            for x in 0..<size.width {
                let u = Int(((Double(x) + 0.5 - Double(size.width) / 2) / scale + middle.x).rounded(.down))
                guard (0..<canvas.width).contains(u) else { continue }
                picture[x, y] = UInt8(clamp(coverage[v * canvas.width + u], 0, 1) * 255 + 0.5)
            }
        }
        return picture
    }
}
