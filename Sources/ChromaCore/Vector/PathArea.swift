import CoreGraphics

extension VectorPath {
    /// Fill geometry in document coordinates. A path that starts filled is bounded by the supplied canvas.
    public func filledPath(in canvas: CGRect) -> CGPath {
        guard usesBooleanGeometry, !isEmpty else { return cgPath }
        let area = PathArea.resolve(subpaths, startsFilled: startsFilled)
        return startsFilled ? area.bounded(by: canvas) : area.boundary
    }
}

/// A finite boundary with a flag for which side is covered. This keeps a leading subtraction
/// independent of the canvas and lets a mask carry the same area through layer placement.
struct PathArea: Sendable {
    // The resolver publishes immutable Core Graphics paths.
    nonisolated(unsafe) let boundary: CGPath
    let isInverted: Bool

    func bounded(by canvas: CGRect) -> CGPath {
        guard !canvas.isEmpty, !canvas.isInfinite, !canvas.isNull else { return CGMutablePath() }
        let domain = CGPath(rect: canvas, transform: nil)
        return Self.apply(isInverted ? .subtract : .intersect, domain, boundary)
    }

    static func resolve(_ contours: [Subpath], startsFilled: Bool) -> Self {
        let empty = CGMutablePath().copy() ?? CGMutablePath()
        var remaining = CubicOutline.elementLimit
        guard contours.count <= remaining else { return Self(boundary: empty, isInverted: false) }

        var components: [(operation: PathOperation, path: CGPath)] = []
        var start = 0
        while start < contours.count {
            let lead = contours[start]
            var end = start + 1
            while end < contours.count, contours[end].operation == nil { end += 1 }
            let path = CGMutablePath()
            for contour in contours[start..<end] {
                guard contour.anchors.count <= remaining, contour.anchors.allSatisfy(CubicOutline.valid) else {
                    return Self(boundary: empty, isInverted: false)
                }
                remaining -= contour.anchors.count
                append(contour, to: path)
            }
            let rule: CGPathFillRule = lead.fillRule == .evenOdd ? .evenOdd : .winding
            components.append((lead.operation ?? .combine, path.normalized(using: rule)))
            start = end
        }

        // Group consecutive identical operations. In particular, subtracting several components
        // is one subtraction of their union. Balanced reduction avoids repeatedly sweeping a growing path.
        func merge(_ range: Range<Int>, using operation: PathOperation) -> CGPath {
            if range.count == 1 { return components[range.lowerBound].path }
            let mid = range.lowerBound + range.count / 2
            return apply(operation, merge(range.lowerBound..<mid, using: operation),
                         merge(mid..<range.upperBound, using: operation))
        }

        var result = empty
        var inverted = startsFilled
        var index = 0
        while index < components.count {
            let operation = components[index].operation
            var end = index + 1
            while end < components.count, components[end].operation == operation { end += 1 }
            let component = merge(index..<end, using: operation == .subtract ? .combine : operation)
            if inverted {
                switch operation {
                case .combine: result = apply(.subtract, result, component)
                case .subtract: result = apply(.combine, result, component)
                case .intersect:
                    result = apply(.subtract, component, result)
                    inverted = false
                case .exclude: result = apply(.exclude, result, component)
                }
            } else {
                result = apply(operation, result, component)
            }
            index = end
        }
        return Self(boundary: result, isInverted: inverted)
    }

    private static func apply(_ operation: PathOperation, _ lhs: CGPath, _ rhs: CGPath) -> CGPath {
        if lhs.isEmpty { return operation == .combine || operation == .exclude ? rhs : lhs }
        if rhs.isEmpty { return operation == .intersect ? rhs : lhs }
        let a = lhs.boundingBoxOfPath, b = rhs.boundingBoxOfPath
        // Touching bounds may share a seam that union and exclusion must remove.
        if a.maxX < b.minX || b.maxX < a.minX || a.maxY < b.minY || b.maxY < a.minY {
            switch operation {
            case .combine, .exclude:
                let path = CGMutablePath()
                path.addPath(lhs)
                path.addPath(rhs)
                return path.copy() ?? path
            case .subtract: return lhs
            case .intersect: return CGMutablePath()
            }
        }
        switch operation {
        case .combine: return lhs.union(rhs, using: .winding)
        case .subtract: return lhs.subtracting(rhs, using: .winding)
        case .intersect: return lhs.intersection(rhs, using: .winding)
        case .exclude: return lhs.symmetricDifference(rhs, using: .winding)
        }
    }

    private static func append(_ contour: Subpath, to path: CGMutablePath) {
        guard contour.anchors.count > 1, let first = contour.anchors.first else { return }
        func segment(from a: PathAnchor, to b: PathAnchor) {
            if !a.hasOutHandle, !b.hasInHandle { path.addLine(to: b.point) }
            else { path.addCurve(to: b.point, control1: a.outHandle, control2: b.inHandle) }
        }
        path.move(to: first.point)
        var previous = first
        for anchor in contour.anchors.dropFirst() {
            segment(from: previous, to: anchor)
            previous = anchor
        }
        if contour.isClosed, previous.hasOutHandle || first.hasInHandle { segment(from: previous, to: first) }
        path.closeSubpath()
    }
}
