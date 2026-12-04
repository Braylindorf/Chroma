// Persisted cubic shape geometry. The unkeyed encoding holds Subpath records.
import CoreGraphics
import Foundation
import Synchronization

/// An editable shape outline in untransformed document pixels. The layer's affine transform maps it to the canvas.
/// Boolean outlines cache their resolved boundary in local coordinates, independent of layer placement.
public struct CubicOutline: Codable, Sendable, Equatable {
    /// Bounds for geometry loaded from a document. The anchor limit applies to the whole outline.
    public static let elementLimit = 65_536
    public let subpaths: [Subpath]
    package let usesBooleanGeometry: Bool

    private final class AreaCache: Sendable {
        let boundary = Mutex<Boundary?>(nil)
        let stroke = Mutex<Stroke?>(nil)
    }

    private struct Boundary: Sendable {
        let domain: CGRect?
        nonisolated(unsafe) let path: CGPath
    }

    private struct Stroke: Sendable {
        let domain: CGRect?
        let width: Double
        let alignment: StrokeAlignment
        nonisolated(unsafe) let path: CGPath
    }

    private let cache = AreaCache()

    func cachedStroke(domain: CGRect?, width: Double, alignment: StrokeAlignment, draw: () -> CGPath) -> CGPath {
        return cache.stroke.withLock { cached in
            if let cached, cached.domain == domain, cached.width == width, cached.alignment == alignment { return cached }
            let stroke = Stroke(domain: domain, width: width, alignment: alignment, path: draw())
            cached = stroke
            return stroke
        }.path
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.subpaths == rhs.subpaths }

    public init?(subpaths: [Subpath]) {
        var remaining = Self.elementLimit
        guard subpaths.count <= Self.elementLimit else { return nil }
        for subpath in subpaths {
            guard subpath.anchors.count <= remaining, subpath.anchors.allSatisfy(Self.valid) else { return nil }
            remaining -= subpath.anchors.count
        }
        self.subpaths = subpaths
        usesBooleanGeometry = subpaths.contains(where: \.usesBooleanGeometry)
    }

    /// The drawable geometry. Isolated anchors cannot fill or stroke and do not expand the shape's bounds.
    public var cgPath: CGPath { drawing(initialFill: nil) }

    package func drawing(initialFill domain: CGRect?) -> CGPath {
        guard usesBooleanGeometry || domain != nil else { return Self.cgPath(for: subpaths) }
        return cache.boundary.withLock { cached in
            if let cached, cached.domain == domain { return cached }
            let area = PathArea.resolve(subpaths, startsFilled: domain != nil)
            let boundary = Boundary(domain: domain, path: domain.map { area.bounded(by: $0) } ?? area.boundary)
            cached = boundary
            return boundary
        }.path
    }

    package static func cgPath(for subpaths: [Subpath]) -> CGPath {
        VectorPath.cgPath(for: subpaths, includingIsolatedAnchors: false)
    }

    static func valid(_ anchor: PathAnchor) -> Bool {
        func validPoint(_ point: CGPoint) -> Bool { abs(point.x) <= 1e9 && abs(point.y) <= 1e9 }
        return validPoint(anchor.point) && validPoint(anchor.inHandle) && validPoint(anchor.outHandle)
    }

    private enum SubpathKey: String, CodingKey { case anchors, isClosed, operation, fillRule }

    public init(from decoder: Decoder) throws {
        var contours = try decoder.unkeyedContainer()
        func corrupt(_ reason: String) -> DecodingError {
            .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: reason))
        }
        guard (contours.count ?? 0) <= Self.elementLimit else { throw corrupt("too many cubic shape subpaths") }
        var decoded: [Subpath] = []
        var remaining = Self.elementLimit
        while !contours.isAtEnd {
            guard decoded.count < Self.elementLimit else { throw corrupt("too many cubic shape subpaths") }
            let contour = try contours.nestedContainer(keyedBy: SubpathKey.self)
            let closed = try contour.decode(Bool.self, forKey: .isClosed)
            var anchors = try contour.nestedUnkeyedContainer(forKey: .anchors)
            guard (anchors.count ?? 0) <= remaining else { throw corrupt("too many cubic shape anchors") }
            var points: [PathAnchor] = []
            while !anchors.isAtEnd {
                guard remaining > 0 else { throw corrupt("too many cubic shape anchors") }
                let anchor = try anchors.decode(PathAnchor.self)
                guard Self.valid(anchor) else { throw corrupt("invalid cubic shape coordinates") }
                points.append(anchor)
                remaining -= 1
            }
            decoded.append(Subpath(anchors: points, isClosed: closed,
                                   operation: try contour.decodeIfPresent(PathOperation.self, forKey: .operation),
                                   fillRule: try contour.decodeIfPresent(PathComponentFillRule.self, forKey: .fillRule)))
        }
        subpaths = decoded
        usesBooleanGeometry = decoded.contains(where: \.usesBooleanGeometry)
    }

    public func encode(to encoder: Encoder) throws {
        var contours = encoder.unkeyedContainer()
        for contour in subpaths { try contours.encode(contour) }
    }
}
