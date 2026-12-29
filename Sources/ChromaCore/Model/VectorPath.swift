// CONTRACT.
// Document paths (the Paths panel): the Work Path and saved paths, edited by the Pen and path selection
// tools. Geometry is in document pixels and maps through crop, resize, rotate and flip with the document.
import CoreGraphics
import Foundation

/// One anchor of a subpath with its two direction handles, all in document coordinates. A handle equal to
/// `point` is retracted (a straight segment on that side).
public struct PathAnchor: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// Handles move independently (or are retracted).
        case corner
        /// Handles stay collinear through the anchor (Convert Point drags them out together).
        case smooth
    }

    public var point: CGPoint
    /// Controls the curve arriving at `point` from the previous anchor.
    public var inHandle: CGPoint
    /// Controls the curve leaving `point` toward the next anchor.
    public var outHandle: CGPoint
    public var kind: Kind

    public init(_ point: CGPoint, in inHandle: CGPoint? = nil, out outHandle: CGPoint? = nil, kind: Kind = .corner) {
        self.point = point
        self.inHandle = inHandle ?? point
        self.outHandle = outHandle ?? point
        self.kind = kind
    }

    public var hasInHandle: Bool { inHandle != point }
    public var hasOutHandle: Bool { outHandle != point }
}

/// How a component's filled area changes the accumulated path area.
public enum PathOperation: String, Codable, Sendable, Hashable {
    case combine, subtract, intersect, exclude
}

/// The fill rule within one path component.
public enum PathComponentFillRule: String, Codable, Sendable, Hashable {
    case winding, evenOdd
}

/// A connected run of cubic Bézier segments.
public struct Subpath: Codable, Sendable, Hashable {
    public var anchors: [PathAnchor]
    public var isClosed: Bool
    /// Starts a component. A nil operation continues the previous component, or starts the first.
    public var operation: PathOperation?
    /// The rule set by the first contour of a component. Nil means nonzero winding.
    public var fillRule: PathComponentFillRule?

    package var usesBooleanGeometry: Bool { operation != nil || fillRule == .evenOdd }

    public init(anchors: [PathAnchor] = [], isClosed: Bool = false) {
        self.anchors = anchors
        self.isClosed = isClosed
    }

    public init(anchors: [PathAnchor] = [], isClosed: Bool = false, operation: PathOperation?,
                fillRule: PathComponentFillRule? = nil) {
        self.init(anchors: anchors, isClosed: isClosed)
        self.operation = operation
        self.fillRule = fillRule
    }
}

/// A path: one or more subpaths. `Document.workPath` holds the unsaved Work Path; `Document.paths` the saved
/// ones, in Paths panel order.
public struct VectorPath: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var subpaths: [Subpath]
    /// The imported fill when it overrides the first operation, or the explicit fill of a mask without contours.
    public var initialFill: Bool?

    package var startsFilled: Bool { initialFill ?? (subpaths.first?.operation == .subtract) }
    package var usesBooleanGeometry: Bool { initialFill != nil || subpaths.contains(where: \.usesBooleanGeometry) }

    public init(id: UUID = UUID(), name: String, subpaths: [Subpath] = []) {
        self.id = id
        self.name = name
        self.subpaths = subpaths
    }

    public var isEmpty: Bool { subpaths.allSatisfy { $0.anchors.isEmpty } }

    /// The path as Core Graphics geometry (document coordinates).
    public var cgPath: CGPath { Self.cgPath(for: subpaths) }

    package static func cgPath(for subpaths: [Subpath], includingIsolatedAnchors: Bool = true) -> CGPath {
        let path = CGMutablePath()
        for sub in subpaths {
            guard let first = sub.anchors.first, includingIsolatedAnchors || sub.anchors.count > 1 else { continue }
            path.move(to: first.point)
            var previous = first
            for anchor in sub.anchors.dropFirst() {
                path.addCurve(to: anchor.point, control1: previous.outHandle, control2: anchor.inHandle)
                previous = anchor
            }
            if sub.isClosed, sub.anchors.count > 1 {
                path.addCurve(to: first.point, control1: previous.outHandle, control2: first.inHandle)
                path.closeSubpath()
            }
        }
        return path
    }

    /// Applies an affine map to every anchor and handle (crop, resize, rotate, flip, Free Transform Path).
    public func applying(_ t: CGAffineTransform) -> VectorPath {
        var out = self
        for s in out.subpaths.indices {
            for a in out.subpaths[s].anchors.indices {
                out.subpaths[s].anchors[a].point = out.subpaths[s].anchors[a].point.applying(t)
                out.subpaths[s].anchors[a].inHandle = out.subpaths[s].anchors[a].inHandle.applying(t)
                out.subpaths[s].anchors[a].outHandle = out.subpaths[s].anchors[a].outHandle.applying(t)
            }
        }
        return out
    }
}

public extension Document {
    /// Looks up the Work Path or a saved path by identity.
    func path(_ id: UUID) -> VectorPath? {
        if workPath?.id == id { return workPath }
        return paths.first { $0.id == id }
    }

    /// The path currently shown on the canvas: the Work Path, a saved path or the active layer's vector mask.
    var activePath: VectorPath? { isVectorMaskActive ? vectorMaskPath : activePathID.flatMap(path) }

    /// Replaces the matching path, or installs a new Work Path, and makes it active.
    mutating func editPath(_ path: VectorPath) {
        if let index = paths.firstIndex(where: { $0.id == path.id }) {
            paths[index] = path
        } else {
            workPath = path
        }
        activePathID = path.id
    }
}

// MARK: The active layer's vector mask among the paths

public extension Document {
    /// Whether the path shown on the canvas is the active layer's vector mask.
    var isVectorMaskActive: Bool { choosesVectorMask && activeLayer?.vectorMask != nil }

    /// The outline of the active layer's vector mask as a path, whether it is the one shown or not. Its ID is the
    /// layer's, because copies of a layer share the stored path's. Empty when `VectorMask.outline` is nil.
    var vectorMaskPath: VectorPath? {
        guard let layer = activeLayer, let mask = layer.vectorMask else { return nil }
        var path = mask.outline ?? VectorPath(name: "")
        path.id = layer.id.raw
        path.name = "\(layer.name) vector mask"
        return path
    }

    /// The ID of the path shown on the canvas, or the active layer's for its vector mask.
    var shownPathID: UUID? { isVectorMaskActive ? activeLayerID?.raw : activePathID }

    /// The Work Path, a saved path or the active layer's vector mask.
    func listedPath(_ id: UUID) -> VectorPath? {
        path(id) ?? (id == activeLayerID?.raw ? vectorMaskPath : nil)
    }

    /// Shows a document path, the active layer's vector mask, or nothing.
    mutating func showPath(_ id: UUID?) {
        activePathID = id.flatMap(path)?.id
        choosesVectorMask = id != nil && id == activeLayerID?.raw && activeLayer?.vectorMask != nil
    }

    /// Keeps `previous`'s vector mask shown in a state recorded with something else shown.
    package mutating func keepVectorMaskShown(from previous: Document) {
        guard previous.choosesVectorMask, previous.activeLayerID == activeLayerID, activeLayer?.vectorMask != nil else { return }
        choosesVectorMask = true
    }
}
