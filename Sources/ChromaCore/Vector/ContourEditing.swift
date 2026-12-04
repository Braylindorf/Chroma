// Changes to how the contours of a path or a curved shape combine. `PathArea` defines what they fill.
import CoreGraphics

extension [Subpath] {
    /// How each contour combines with the ones before it: its component's operation.
    package var operations: [PathOperation] {
        var operation = PathOperation.combine
        return enumerated().map { i, contour in
            if i == 0 || contour.operation != nil { operation = contour.operation ?? .combine }
            return operation
        }
    }

    /// Gives each selected contour an operation, in a component of its own with the fill rule it had. A contour that
    /// followed a selected one in its component keeps its part there by starting one with the same operation and rule.
    /// Contours that already combine this way stay as they are stored.
    package func setting(_ operation: PathOperation, for selected: Set<Int>) -> [Subpath] {
        var result = self
        var lead = 0
        for (i, role) in operations.enumerated() {
            if self[i].operation != nil { lead = i }
            guard role != operation else { continue }
            let isSelected = selected.contains(i)
            guard isSelected || (i > lead && selected.contains(i - 1)) else { continue }
            result[i].operation = isSelected ? operation : role
            result[i].fillRule = self[lead].fillRule
        }
        return result
    }
}

/// The outline of the area contours fill, as contours that draw it without operations.
package enum MergedContours: Equatable, Sendable {
    case contours([Subpath])
    /// The contours already are that outline.
    case unchanged
    /// The contours fill no area.
    case empty
    /// The contours or their outline exceed what a path can hold.
    case tooComplex

    /// `canvas` bounds the area when it starts filled.
    package init(_ contours: [Subpath], startsFilled: Bool, canvas: CGRect) {
        guard CubicOutline(subpaths: contours) != nil else { self = .tooComplex; return }
        let area = PathArea.resolve(contours, startsFilled: startsFilled)
        let outline = startsFilled ? area.bounded(by: canvas) : area.boundary
        // More than resolving an area moves a point. The error grows with the size of the path.
        let bounds = outline.boundingBoxOfPath
        let tolerance = outline.isEmpty ? 0 : max(bounds.width, bounds.height) * 1e-7
        var merged = Self.contours(of: outline, tolerance: tolerance)
        if merged.isEmpty { self = .empty; return }
        guard CubicOutline(subpaths: merged) != nil else { self = .tooComplex; return }
        if !startsFilled, Self.isOutline(contours, merged, tolerance: tolerance) { self = .unchanged; return }
        // Where edges only touch, an outline can have crossings of its own. Resolving it again removes them.
        for _ in 0..<3 {
            let next = Self.contours(of: PathArea.resolve(merged, startsFilled: false).boundary, tolerance: tolerance)
            if next.isEmpty || CubicOutline(subpaths: next) == nil || Self.isOutline(merged, next, tolerance: tolerance) { break }
            merged = next
        }
        self = .contours(merged)
    }

    private static func contours(of path: CGPath, tolerance: CGFloat) -> [Subpath] {
        CubicOutline.contours(of: path, closingOpenContours: true).compactMap { contour in
            var anchors = contour.anchors
            // Crossings found twice leave a segment too short to see. The last one can end where the contour starts.
            for i in anchors.indices.reversed() where anchors.count > 1 {
                let before = (i + anchors.count - 1) % anchors.count
                let points = [anchors[before].outHandle, anchors[i].inHandle, anchors[i].point]
                guard points.allSatisfy({ $0.isNear(anchors[before].point, within: tolerance) }) else { continue }
                let next = anchors[i]
                anchors[before].outHandle = next.hasOutHandle ? next.outHandle : anchors[before].point
                anchors.remove(at: i)
            }
            // Two anchors enclose an area only with a curve between them.
            guard anchors.count > 2 || anchors.contains(where: { $0.hasInHandle || $0.hasOutHandle }) else { return nil }
            for i in anchors.indices { anchors[i].kind = CubicOutline.isSmooth(anchors[i]) ? .smooth : .corner }
            return Subpath(anchors: anchors, isClosed: true)
        }
    }

    // MARK: Comparing

    /// Whether `merged` is nothing but the contours themselves: none open, none with an operation, and none that
    /// crosses itself or another.
    private static func isOutline(_ contours: [Subpath], _ merged: [Subpath], tolerance: CGFloat) -> Bool {
        guard contours.count == merged.count, contours.allSatisfy({ $0.isClosed && $0.anchors.count > 1 }),
              contours.dropFirst().allSatisfy({ $0.operation == nil }),
              contours[0].operation == nil || contours[0].operation == .combine,
              contours.count == 1 || contours[0].fillRule != .evenOdd else { return false }
        if Self.match(contours, merged, tolerance: tolerance) { return true }
        // Resolving an area can drop an anchor in the middle of a straight line, so compare with each contour resolved alone.
        let alone = contours.flatMap {
            Self.contours(of: PathArea.resolve([Subpath(anchors: $0.anchors, isClosed: true)], startsFilled: false).boundary, tolerance: tolerance)
        }
        return Self.match(alone, merged, tolerance: tolerance)
    }

    /// Whether the lists hold the same contours in any order.
    private static func match(_ contours: [Subpath], _ others: [Subpath], tolerance: CGFloat) -> Bool {
        guard contours.count == others.count else { return false }
        func column(_ x: CGFloat) -> CGFloat { (x / max(tolerance * 2, 1)).rounded(.down) }
        var left = Dictionary(grouping: contours) { column($0.left) }
        return others.allSatisfy { contour in
            for key in Set([column(contour.left - tolerance), column(contour.left + tolerance)]) {
                guard let match = left[key]?.firstIndex(where: { contour.traces($0, within: tolerance) }) else { continue }
                left[key]?.remove(at: match)
                return true
            }
            return false
        }
    }
}

private extension CGPoint {
    func isNear(_ other: CGPoint, within tolerance: CGFloat) -> Bool { abs(x - other.x) <= tolerance && abs(y - other.y) <= tolerance }
}

private extension Subpath {
    var left: CGFloat { anchors.lazy.map(\.point.x).min() ?? 0 }

    /// Whether two closed contours have the same anchors, from any start and in either direction.
    func traces(_ other: Subpath, within tolerance: CGFloat) -> Bool {
        let count = anchors.count
        guard count == other.anchors.count else { return false }
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool { a.isNear(b, within: tolerance) }
        for start in 0..<count where near(anchors[0].point, other.anchors[start].point) {
            let forward = (0..<count).allSatisfy { i in
                let a = anchors[i], b = other.anchors[(start + i) % count]
                return near(a.point, b.point) && near(a.inHandle, b.inHandle) && near(a.outHandle, b.outHandle)
            }
            if forward { return true }
            let backward = (0..<count).allSatisfy { i in
                let a = anchors[i], b = other.anchors[(start + count - i) % count]
                return near(a.point, b.point) && near(a.inHandle, b.outHandle) && near(a.outHandle, b.inHandle)
            }
            if backward { return true }
        }
        return false
    }
}
