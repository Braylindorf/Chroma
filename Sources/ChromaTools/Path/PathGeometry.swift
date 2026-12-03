import ChromaCore
import CoreGraphics

struct PathCubic {
    let start, outgoing, incoming, end: CGPoint

    init(_ start: CGPoint, _ outgoing: CGPoint, _ incoming: CGPoint, _ end: CGPoint) {
        self.start = start
        self.outgoing = outgoing
        self.incoming = incoming
        self.end = end
    }

    init(_ a: PathAnchor, _ b: PathAnchor) { self.init(a.point, a.outHandle, b.inHandle, b.point) }

    func split(at t: CGFloat) -> (PathCubic, PathCubic) {
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { a + (b - a) * t }
        let a = mix(start, outgoing), b = mix(outgoing, incoming), c = mix(incoming, end)
        let d = mix(a, b), e = mix(b, c), point = mix(d, e)
        return (PathCubic(start, a, d, point), PathCubic(point, e, c, end))
    }

    func point(at t: CGFloat) -> CGPoint {
        let u = 1 - t
        return start * (u*u*u) + outgoing * (3*u*u*t) + incoming * (3*u*t*t) + end * (t*t*t)
    }

    func applying(_ transform: CGAffineTransform) -> Self {
        Self(start.applying(transform), outgoing.applying(transform), incoming.applying(transform), end.applying(transform))
    }

    /// Skips a curve when the convex hull of its control points misses the requested region.
    func intersects(_ rect: CGRect) -> Bool {
        min(start.x, outgoing.x, incoming.x, end.x) <= rect.maxX &&
        max(start.x, outgoing.x, incoming.x, end.x) >= rect.minX &&
        min(start.y, outgoing.y, incoming.y, end.y) <= rect.maxY &&
        max(start.y, outgoing.y, incoming.y, end.y) >= rect.minY
    }

    private func chordError(preserveParameter: Bool) -> CGFloat {
        let delta = end - start
        if preserveParameter {
            // A collinear cubic can still have nonuniform parameter spacing.
            let third = delta * (1.0 / 3)
            return max(pathLength(outgoing - (start + third)), pathLength(incoming - (end - third)))
        }
        let length = pathDot(delta, delta)
        return max(distanceToChord(outgoing, length: length), distanceToChord(incoming, length: length))

        func distanceToChord(_ point: CGPoint, length: CGFloat) -> CGFloat {
            let t = length > 0 ? clamp(pathDot(point - start, delta) / length, 0, 1) : 0
            return pathLength(point - (start + delta * t))
        }
    }

    /// Visits a tolerance-bounded polyline with its original cubic parameter intervals.
    func chords(tolerance: CGFloat, preserveParameter: Bool = false, clippingTo rect: CGRect? = nil,
                _ visit: (CGPoint, CGPoint, CGFloat, CGFloat) -> Void) {
        func walk(_ curve: Self, _ lo: CGFloat, _ hi: CGFloat, _ depth: Int) {
            if let rect, !curve.intersects(rect) { return }
            guard depth < 16, curve.chordError(preserveParameter: preserveParameter) > tolerance else {
                visit(curve.start, curve.end, lo, hi)
                return
            }
            let (left, right) = curve.split(at: 0.5)
            let middle = (lo + hi) / 2
            walk(left, lo, middle, depth + 1)
            walk(right, middle, hi, depth + 1)
        }
        walk(self, 0, 1, 0)
    }

    func nearest(to point: CGPoint, within radius: CGFloat) -> (distance: CGFloat, t: CGFloat)? {
        let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        var best = radius
        var parameter: CGFloat?
        chords(tolerance: 0.2, preserveParameter: true, clippingTo: rect) { a, b, lo, hi in
            let delta = b - a
            let length = pathDot(delta, delta)
            let u = length > 0 ? clamp(pathDot(point - a, delta) / length, 0, 1) : 0
            let distance = pathLength(point - (a + delta * u))
            if distance < best {
                best = distance
                parameter = lo + (hi - lo) * u
            }
        }
        return parameter.map { (best, $0) }
    }
}

func pathDot(_ a: CGPoint, _ b: CGPoint) -> CGFloat { a.x * b.x + a.y * b.y }
func pathLength(_ vector: CGPoint) -> CGFloat { hypot(vector.x, vector.y) }
func pathUnit(_ vector: CGPoint) -> CGPoint {
    let length = pathLength(vector)
    return length > 0 ? vector * (1 / length) : .zero
}

func pathConstrained(_ point: CGPoint, from origin: CGPoint, modifiers: ToolModifiers) -> CGPoint {
    guard modifiers.contains(.shift) else { return point }
    let delta = point - origin
    let step = CGFloat.pi / 4
    let angle = (atan2(delta.y, delta.x) / step).rounded() * step
    return origin + CGPoint(x: cos(angle), y: sin(angle)) * pathLength(delta)
}

extension Subpath {
    var segmentCount: Int { anchors.count > 1 ? anchors.count - (isClosed ? 0 : 1) : 0 }
    func successor(_ i: Int) -> Int { (i + 1) % anchors.count }
    func segment(_ i: Int) -> PathCubic { PathCubic(anchors[i], anchors[successor(i)]) }

    mutating func splitSegment(_ index: Int, at t: CGFloat) {
        let curve = segment(index)
        if curve.start == curve.outgoing, curve.end == curve.incoming {
            anchors.insert(PathAnchor(curve.point(at: t)), at: index + 1)
            return
        }
        let (left, right) = curve.split(at: t)
        anchors[index].outHandle = left.outgoing
        anchors[successor(index)].inHandle = right.incoming
        let smooth = left.end != left.incoming && right.start != right.outgoing
        anchors.insert(PathAnchor(left.end, in: left.incoming, out: right.outgoing,
                                  kind: smooth ? .smooth : .corner), at: index + 1)
    }

    mutating func deleteAnchor(_ index: Int) {
        // Keep endpoint tangents. Refit the lengths to the old curves to minimize shape change.
        if anchors.count > 2, isClosed || (index > 0 && index < anchors.count - 1) {
            let previous = (index + anchors.count - 1) % anchors.count
            let next = successor(index)
            let left = segment(previous), right = segment(index)
            let leftLength = pathLength(left.end - left.start), rightLength = pathLength(right.end - right.start)
            let split = max(0.05, min(0.95, leftLength / max(0.001, leftLength + rightLength)))
            let samples = (0...16).map { i -> CGPoint in
                let t = CGFloat(i) / 16
                return t <= split ? left.point(at: t / split) : right.point(at: (t - split) / (1 - split))
            }
            let from = pathUnit(left.outgoing - left.start), to = pathUnit(right.incoming - right.end)
            let fitted = PathFit.generate(samples[...], parameters: (0...16).map { CGFloat($0) / 16 },
                                          from: from, to: to)
            anchors[previous].outHandle = fitted.outgoing
            anchors[next].inHandle = fitted.incoming
        }
        anchors.remove(at: index)
        if anchors.count < 2 { isClosed = false }
    }

    mutating func updateCurvature() {
        guard anchors.count > 1 else { return }
        for i in anchors.indices {
            guard anchors[i].kind == .smooth else { continue }
            let point = anchors[i].point
            let previous = (isClosed || i > 0) ? anchors[(i + anchors.count - 1) % anchors.count].point : point
            let next = (isClosed || i + 1 < anchors.count) ? anchors[successor(i)].point : point
            let backward = point - previous, forward = next - point
            let before = pathLength(backward), after = pathLength(forward)
            let tangent = before > 0 && after > 0
                ? (pathUnit(backward) * after + pathUnit(forward) * before) * (1 / (before + after))
                : pathUnit(before > 0 ? backward : forward)
            anchors[i].inHandle = point - tangent * (before / 3)
            anchors[i].outHandle = point + tangent * (after / 3)
        }
    }
}

extension PathAnchor {
    mutating func translate(by delta: CGPoint) {
        point = point + delta
        inHandle = inHandle + delta
        outHandle = outHandle + delta
    }

    mutating func setHandle(_ point: CGPoint, incoming: Bool, independent: Bool) {
        if incoming { inHandle = point } else { outHandle = point }
        if independent { kind = .corner }
        guard kind == .smooth, point != self.point else { return }
        let opposite = self.point + pathUnit(self.point - point) *
            pathLength((incoming ? outHandle : inHandle) - self.point)
        if incoming { outHandle = opposite } else { inHandle = opposite }
    }

    mutating func setTangent(to handle: CGPoint) {
        kind = handle == point ? .corner : .smooth
        outHandle = handle
        inHandle = point + (point - handle)
    }
}
