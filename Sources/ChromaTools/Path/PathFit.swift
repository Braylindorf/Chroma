import ChromaCore
import CoreGraphics

/// Fit cubics with chord-length parameters and a least-squares solve for the two tangent lengths.
/// Split at the worst sample and share its tangent when one cubic cannot meet the tolerance.
enum PathFit {
    static func fit(_ points: [CGPoint], tolerance: CGFloat) -> [PathAnchor] {
        guard let first = points.first, let last = points.last else { return [] }
        guard points.count > 1 else { return [PathAnchor(first)] }
        var anchors = [PathAnchor(first)]
        func fit(_ points: ArraySlice<CGPoint>, from: CGPoint, to: CGPoint, depth: Int) {
            var parameters: [CGFloat] = [0]
            for i in points.indices.dropFirst() {
                parameters.append((parameters.last ?? 0) + pathLength(points[i] - points[i - 1]))
            }
            guard let length = parameters.last, length > 0 else { return }
            for i in parameters.indices { parameters[i] /= length }
            let curve = generate(points, parameters: parameters, from: from, to: to)
            var worst: CGFloat = 0
            var split = points.startIndex + points.count / 2
            for (i, t) in zip(points.indices, parameters).dropFirst().dropLast() {
                let error = pathLength(points[i] - curve.point(at: t))
                if error > worst { worst = error; split = i }
            }
            if worst <= tolerance || points.count <= 2 {
                let previous = anchors.count - 1
                anchors[previous].outHandle = curve.outgoing
                if previous > 0 { anchors[previous].kind = .smooth }
                anchors.append(PathAnchor(curve.end, in: curve.incoming))
                return
            }
            // Protect against a run of worst points at successive endpoints.
            if depth >= 12 { split = points.startIndex + points.count / 2 }
            let tangent = pathUnit(points[split + 1] - points[split - 1])
            fit(points[...split], from: from, to: tangent * -1, depth: depth + 1)
            fit(points[split...], from: tangent, to: to, depth: depth + 1)
        }
        fit(points[...], from: pathUnit(points[1] - first),
            to: pathUnit(points[points.count - 2] - last), depth: 0)
        return anchors
    }

    static func generate(_ points: ArraySlice<CGPoint>, parameters: [CGFloat], from: CGPoint, to: CGPoint) -> PathCubic {
        let a = points[points.startIndex], b = points[points.endIndex - 1]
        var c00: CGFloat = 0, c01: CGFloat = 0, c11: CGFloat = 0, x0: CGFloat = 0, x1: CGFloat = 0
        for (point, t) in zip(points, parameters) {
            let u = 1 - t
            let b1 = 3*u*u*t, b2 = 3*u*t*t
            let v = from * b1, w = to * b2
            let residual = point - (a * (u*u*u + b1) + b * (b2 + t*t*t))
            c00 += pathDot(v, v)
            c01 += pathDot(v, w)
            c11 += pathDot(w, w)
            x0 += pathDot(v, residual)
            x1 += pathDot(w, residual)
        }
        let det = c00*c11 - c01*c01
        let chord = pathLength(b - a)
        var first = det > 1e-12 ? (c11*x0 - c01*x1) / det : (c00 > 0 ? x0 / c00 : 0)
        var last = det > 1e-12 ? (c00*x1 - c01*x0) / det : (c11 > 0 ? x1 / c11 : 0)
        if first <= 1e-6 * chord || first > 4 * chord { first = chord / 3 }
        if last <= 1e-6 * chord || last > 4 * chord { last = chord / 3 }
        return PathCubic(a, a + from * first, b + to * last, b)
    }

    /// Douglas–Peucker simplification preserves corners while removing pixel-edge sampling detail.
    static func simplify(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep: Set<Int> = [0, points.count - 1]
        var ranges = [0...(points.count - 1)]
        while let range = ranges.popLast() {
            let a = points[range.lowerBound], b = points[range.upperBound]
            let length = pathDot(b - a, b - a)
            var worst = tolerance
            var split: Int?
            for i in range.dropFirst().dropLast() {
                let t = length > 0 ? clamp(pathDot(points[i] - a, b - a) / length, 0, 1) : 0
                let distance = pathLength(points[i] - (a + (b - a) * t))
                if distance > worst { worst = distance; split = i }
            }
            if let split {
                keep.insert(split)
                ranges.append(range.lowerBound...split)
                ranges.append(split...range.upperBound)
            }
        }
        return keep.sorted().map { points[$0] }
    }
}
