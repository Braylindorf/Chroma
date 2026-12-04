import CoreGraphics

extension CubicOutline {
    /// Converts Quartz path elements to anchors without flattening curves.
    static func contours(of path: CGPath, closingOpenContours: Bool = false) -> [Subpath] {
        var result: [Subpath] = []
        var anchors: [PathAnchor] = []
        func curve(_ control1: CGPoint, _ control2: CGPoint, to point: CGPoint) {
            guard !anchors.isEmpty else { return }
            anchors[anchors.count - 1].outHandle = control1
            anchors.append(PathAnchor(point, in: control2))
        }
        func finish(closed: Bool = false) {
            defer { anchors.removeAll(keepingCapacity: true) }
            let closed = closed || closingOpenContours
            // A curve back to the start arrives at the first anchor.
            if closed, anchors.count > 1, let last = anchors.last, last.point == anchors[0].point {
                anchors.removeLast()
                anchors[0].inHandle = last.inHandle
            }
            guard anchors.count > 1 else { return }
            for i in anchors.indices where isSmooth(anchors[i]) { anchors[i].kind = .smooth }
            result.append(Subpath(anchors: anchors, isClosed: closed))
        }
        path.applyWithBlock { element in
            let p = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                finish()
                anchors.append(PathAnchor(p[0]))
            case .addLineToPoint:
                anchors.append(PathAnchor(p[0]))
            case .addQuadCurveToPoint:
                guard let start = anchors.last?.point else { return }
                func toward(_ end: CGPoint) -> CGPoint {
                    CGPoint(x: end.x + (p[0].x - end.x) * 2 / 3, y: end.y + (p[0].y - end.y) * 2 / 3)
                }
                curve(toward(start), toward(p[1]), to: p[1])
            case .addCurveToPoint:
                curve(p[0], p[1], to: p[2])
            case .closeSubpath:
                finish(closed: true)
            @unknown default: break
            }
        }
        finish()
        return result
    }

    static func isSmooth(_ anchor: PathAnchor) -> Bool {
        guard anchor.hasInHandle, anchor.hasOutHandle else { return false }
        let a = anchor.inHandle - anchor.point, b = anchor.outHandle - anchor.point
        let lengths = hypot(a.x, a.y) * hypot(b.x, b.y)
        return a.x * b.x + a.y * b.y < 0 && abs(a.x * b.y - a.y * b.x) <= lengths * 0.01
    }
}
