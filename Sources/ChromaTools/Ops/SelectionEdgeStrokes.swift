import ChromaCore
import CoreGraphics
import Foundation

/// One stroke of Select and Mask's Refine Edge brush: a round, hard tip drawn along straight segments.
public struct SelectionEdgeStroke: Sendable, Equatable {
    public let points: [CGPoint]
    public let diameter: Double
    /// Takes the painted area out of the detection band instead of adding it.
    public let erases: Bool
    let bounds: CGRect

    public init(points: [CGPoint], diameter: Double, erases: Bool = false) {
        self.points = points.filter { $0.x.isFinite && $0.y.isFinite }
        self.diameter = diameter.isFinite ? max(diameter, 0) : 0
        self.erases = erases
        bounds = self.points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            .insetBy(dx: -self.diameter / 2, dy: -self.diameter / 2)
    }
}

/// Where the detection band was painted, in order: a later stroke wins over an earlier one. The geometry is kept rather
/// than a mask, so a small preview and the full-size result draw the same outline at the resolution each needs.
public struct SelectionEdgeStrokes: Sendable, Equatable {
    public private(set) var strokes: [SelectionEdgeStroke]
    /// The farthest Decontaminate Colors looks for a fully selected color because of a stroke.
    private var longestReach = 500.0

    public init(_ strokes: [SelectionEdgeStroke] = []) {
        self.strokes = strokes.filter { !$0.points.isEmpty && $0.diameter > 0 }
    }

    public var isEmpty: Bool { strokes.isEmpty }
    /// A stroke that adds can detect an edge at any Radius. Erasing only takes away from a band that is there.
    public var adds: Bool { strokes.contains { !$0.erases } }

    /// The same strokes for a mask scaled by `factor` (a preview of a smaller copy).
    public func scaled(by factor: Double) -> SelectionEdgeStrokes {
        guard factor != 1 else { return self }
        var result = self
        result.longestReach = longestReach * factor
        result.strokes = strokes.map { stroke in
            SelectionEdgeStroke(points: stroke.points.map { CGPoint(x: $0.x * factor, y: $0.y * factor) },
                                diameter: stroke.diameter * factor, erases: stroke.erases)
        }
        return result
    }

    var addedBounds: IntRect? {
        let bounds = strokes.filter { !$0.erases }.reduce(CGRect.null) { $0.union($1.bounds) }
        return bounds.isNull ? nil : IntRect(enclosing: bounds)
    }

    var colorReach: Int {
        Int(min(strokes.filter { !$0.erases }.map(\.diameter).max() ?? 0, longestReach).rounded(.up))
    }

    /// What the last stroke over a pixel's center did. `wasAdded` stays after an erasing stroke: the pixel keeps its
    /// selection, but it held detail the person painted over and can't stand for the plain subject or background.
    struct Paint: OptionSet {
        let rawValue: UInt8
        static let added = Paint(rawValue: 1), erased = Paint(rawValue: 2), wasAdded = Paint(rawValue: 4)
    }

    /// The strokes drawn in order. `margin` widens the added areas.
    func paint(in region: IntRect, margin: Double = 0) throws -> [Paint] {
        var result = [Paint](repeating: [], count: region.area)
        let frame = region.cgRect
        try result.withUnsafeMutableBufferPointer { pixels in
            for stroke in strokes {
                try Task.checkCancellation()
                let radius = stroke.diameter / 2 + (stroke.erases ? 0 : margin)
                guard stroke.bounds.insetBy(dx: -margin, dy: -margin).intersects(frame) else { continue }
                for i in stroke.points.indices {
                    let a = stroke.points[max(i - 1, 0)], b = stroke.points[i]
                    if i == 0, stroke.points.count > 1 { continue }
                    let top = max(region.minY, Int(clamp(min(a.y, b.y) - radius - 0.5, frame.minY, frame.maxY).rounded(.up)))
                    let bottom = min(region.maxY - 1, Int(clamp(max(a.y, b.y) + radius - 0.5, frame.minY - 1, frame.maxY).rounded(.down)))
                    guard top <= bottom else { continue }
                    for y in top...bottom {
                        guard let span = Self.span(from: a, to: b, radius: radius, at: Double(y) + 0.5) else { continue }
                        let first = Int(clamp(span.lowerBound - 0.5, frame.minX, frame.maxX).rounded(.up)) - region.minX
                        let last = Int(clamp(span.upperBound - 0.5, frame.minX - 1, frame.maxX - 1).rounded(.down)) - region.minX
                        guard first <= last else { continue }
                        let row = (y - region.minY) * region.width
                        if stroke.erases {
                            for i in row + first...row + last { pixels[i] = pixels[i].intersection(.wasAdded).union(.erased) }
                        } else {
                            pixels[row + first...row + last].update(repeating: [.added, .wasAdded])
                        }
                    }
                }
            }
        }
        return result
    }

    /// The part of a horizontal line inside the round-ended segment. The shape is convex, so there is only one.
    private static func span(from a: CGPoint, to b: CGPoint, radius: Double, at y: Double) -> ClosedRange<Double>? {
        var low = Double.infinity, high = -Double.infinity
        for end in [a, b] {
            let height = radius * radius - (y - end.y) * (y - end.y)
            guard height >= 0 else { continue }
            low = min(low, end.x - height.squareRoot())
            high = max(high, end.x + height.squareRoot())
        }
        let dx = b.x - a.x, dy = b.y - a.y
        let length = (dx * dx + dy * dy).squareRoot()
        if length > 0 {
            // The straight sides: no farther than the radius from the line, and between its ends.
            var sideLow = -Double.infinity, sideHigh = Double.infinity
            for (slope, offset, range) in [(dy, (y - a.y) * -dx, -radius * length...radius * length),
                                           (dx, (y - a.y) * dy, 0...length * length)] {
                if slope == 0 {
                    if !range.contains(offset) { sideLow = .infinity }
                } else {
                    let p = a.x + (range.lowerBound - offset) / slope, q = a.x + (range.upperBound - offset) / slope
                    sideLow = max(sideLow, min(p, q))
                    sideHigh = min(sideHigh, max(p, q))
                }
            }
            if sideLow <= sideHigh { low = min(low, sideLow); high = max(high, sideHigh) }
        }
        return low <= high ? low...high : nil
    }
}
