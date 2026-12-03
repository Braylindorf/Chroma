import ChromaCore
import CoreGraphics

struct SelectionBrushStroke: Sendable {
    var points: [CGPoint]
    let diameter: Double
    let hardness: Double
    let subtracting: Bool

    func apply(to base: Selection?, size: IntSize) throws -> SelectionChange {
        guard let first = points.first, !size.isEmpty, !subtracting || base != nil else { return .unchanged }
        var mask = base?.mask ?? GrayBuffer(size: size)
        let radius = diameter / 2
        let hardRadius = radius * (hardness.isFinite ? clamp(hardness, 0, 1) : 1)
        var changed: IntRect?
        try mask.data.withUnsafeMutableBufferPointer { output in
            try (base?.mask.data ?? []).withUnsafeBufferPointer { input in
                var start = first
                for end in points {
                    let segment = Segment(start: start, end: end)
                    changed = changed.union(try segment.paint(size: size, radius: radius, hardRadius: hardRadius,
                                                              subtracting: subtracting, base: input, output: output))
                    start = end
                }
            }
        }
        guard let changed else { return .unchanged }
        let result = Selection(mask: mask, nonZeroWithin: changed.union(base?.bounds ?? changed))
        return .replace(result.isEmpty ? nil : result)
    }

    private struct Segment {
        let start: CGPoint
        let delta: CGPoint
        let lengthSquared: Double

        init(start: CGPoint, end: CGPoint) {
            self.start = start
            delta = end - start
            lengthSquared = delta.x * delta.x + delta.y * delta.y
        }

        func paint(size: IntSize, radius: Double, hardRadius: Double, subtracting: Bool,
                   base: UnsafeBufferPointer<UInt8>, output: UnsafeMutableBufferPointer<UInt8>) throws -> IntRect? {
            guard lengthSquared.isFinite else { return nil }
            let end = start + delta
            let outer = radius + 0.5
            let inner = max(0, hardRadius - 0.5)
            let outerSquared = outer * outer, innerSquared = inner * inner
            let top = Int(clamp(floor(min(start.y, end.y) - outer), 0, Double(size.height)))
            let bottom = Int(clamp(ceil(max(start.y, end.y) + outer), 0, Double(size.height)))
            var dirty: IntRect?
            for y in top..<bottom {
                try Task.checkCancellation()
                let cy = Double(y) + 0.5 - start.y
                // Limit the x span to the part of the segment that could reach this row.
                let a = delta.y == 0 ? 0 : clamp((cy - outer) / delta.y, 0, 1)
                let b = delta.y == 0 ? 1 : clamp((cy + outer) / delta.y, 0, 1)
                let xa = start.x + a * delta.x, xb = start.x + b * delta.x
                let left = Int(clamp(floor(min(xa, xb) - outer), 0, Double(size.width)))
                let right = Int(clamp(ceil(max(xa, xb) + outer), 0, Double(size.width)))
                var first = right, last = left
                for x in left..<right {
                    let cx = Double(x) + 0.5 - start.x
                    let t = lengthSquared > 0 ? clamp((cx * delta.x + cy * delta.y) / lengthSquared, 0, 1) : 0
                    let dx = cx - t * delta.x, dy = cy - t * delta.y
                    let distance = dx * dx + dy * dy
                    guard distance < outerSquared else { continue }
                    let coverage = distance <= innerSquared ? 255
                        : Int((255 * (outer - distance.squareRoot()) / (outer - inner)).rounded())
                    let index = y * size.width + x
                    let before = output[index]
                    // A crossing or overlapping segment uses the strongest footprint once per stroke.
                    let after = subtracting ? min(before, UInt8(Int(base[index]) * (255 - coverage) / 255))
                        : max(before, UInt8(coverage))
                    if after != before {
                        output[index] = after
                        first = min(first, x)
                        last = x
                    }
                }
                if first <= last { dirty = dirty.union(IntRect(x: first, y: y, width: last - first + 1, height: 1)) }
            }
            return dirty
        }
    }
}
