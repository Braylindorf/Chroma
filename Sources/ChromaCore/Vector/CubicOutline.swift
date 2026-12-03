// Persisted cubic shape geometry. The unkeyed encoding holds Subpath records.
import CoreGraphics
import Foundation

/// An editable shape outline in untransformed document pixels. The layer's affine transform maps it to the canvas.
/// Fill uses nonzero winding and implicitly closes open contours, as document path fill does.
public struct CubicOutline: Codable, Sendable, Equatable {
    /// Bounds for geometry loaded from a document. The anchor limit applies to the whole outline.
    public static let elementLimit = 65_536
    public let subpaths: [Subpath]

    public init?(subpaths: [Subpath]) {
        var remaining = Self.elementLimit
        guard subpaths.count <= Self.elementLimit else { return nil }
        for subpath in subpaths {
            guard subpath.anchors.count <= remaining, subpath.anchors.allSatisfy(Self.valid) else { return nil }
            remaining -= subpath.anchors.count
        }
        self.subpaths = subpaths
    }

    /// The drawable geometry. Isolated anchors cannot fill or stroke and do not expand the shape's bounds.
    public var cgPath: CGPath { Self.cgPath(for: subpaths) }

    package static func cgPath(for subpaths: [Subpath]) -> CGPath {
        VectorPath.cgPath(for: subpaths, includingIsolatedAnchors: false)
    }

    private static func valid(_ anchor: PathAnchor) -> Bool {
        func validPoint(_ point: CGPoint) -> Bool { abs(point.x) <= 1e9 && abs(point.y) <= 1e9 }
        return validPoint(anchor.point) && validPoint(anchor.inHandle) && validPoint(anchor.outHandle)
    }

    private enum SubpathKey: String, CodingKey { case anchors, isClosed }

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
            decoded.append(Subpath(anchors: points, isClosed: closed))
        }
        subpaths = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var contours = encoder.unkeyedContainer()
        for contour in subpaths { try contours.encode(contour) }
    }
}
