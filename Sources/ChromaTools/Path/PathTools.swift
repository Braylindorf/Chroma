import ChromaCore
import CoreGraphics
import Foundation

/// An anchor's location within a path overlay.
public struct PathAnchorIndex: Hashable, Sendable {
    public let subpath: Int
    public let anchor: Int

    public init(subpath: Int, anchor: Int) {
        self.subpath = subpath
        self.anchor = anchor
    }
}

/// The Pen tools and the path selection tools, which edit `Document.workPath` and `Document.paths`.
public enum PathTools {
    /// Whether this tool edits document paths.
    public static func contains(_ id: ToolID) -> Bool { id.group == .pen || id.group == .pathSelection }

    /// Creates a tool in the path family, or nil for other tools.
    @MainActor public static func make(_ id: ToolID) -> (any Tool)? {
        contains(id) ? PathEditingTool(id) : nil
    }
}

/// Options-bar settings for the path tools.
public struct PathOptions: Sendable, Equatable {
    /// Switch the Pen to add or delete when it touches existing geometry.
    public var autoAddDelete = true
    /// Maximum fitting error for the Freeform Pen in document pixels.
    public var curveFit: Double = 2
    /// Follow visible composite edges with the Freeform Pen.
    public var magnetic = false
    public var magneticWidth: Double = 10
    public var magneticContrast: Double = 0.1
    public var magneticFrequency: Double = 57

    public init() {}
}

enum PathHit {
    case anchor(PathAnchorIndex)
    case handle(PathAnchorIndex, incoming: Bool)
    case segment(PathAnchorIndex, t: CGFloat)
    case interior(Int)

    var anchor: PathAnchorIndex? {
        switch self {
        case .anchor(let index), .handle(let index, _): index
        default: nil
        }
    }

    var subpath: Int {
        switch self {
        case .anchor(let index), .handle(let index, _), .segment(let index, _): index.subpath
        case .interior(let index): index
        }
    }
}

extension VectorPath {
    func hit(_ point: CGPoint, transform: CGAffineTransform, handles: Set<PathAnchorIndex> = [],
             allHandles: Bool = false, interior: Bool = false) -> PathHit? {
        let viewPoint = point.applying(transform)
        let radius: CGFloat = 6
        var nearest = radius
        var hit: PathHit?
        for s in subpaths.indices.reversed() {
            for a in subpaths[s].anchors.indices.reversed() {
                let anchor = subpaths[s].anchors[a]
                let index = PathAnchorIndex(subpath: s, anchor: a)
                func test(_ candidate: CGPoint, _ kind: PathHit) {
                    let distance = pathLength(candidate.applying(transform) - viewPoint)
                    if distance < nearest { nearest = distance; hit = kind }
                }
                test(anchor.point, .anchor(index))
                if allHandles || handles.contains(index) {
                    if anchor.hasInHandle { test(anchor.inHandle, .handle(index, incoming: true)) }
                    if anchor.hasOutHandle { test(anchor.outHandle, .handle(index, incoming: false)) }
                }
            }
        }
        if hit != nil { return hit }
        for s in subpaths.indices.reversed() {
            let sub = subpaths[s]
            for a in 0..<sub.segmentCount {
                let curve = sub.segment(a).applying(transform)
                if let (distance, t) = curve.nearest(to: viewPoint, within: nearest) {
                    nearest = distance
                    hit = .segment(PathAnchorIndex(subpath: s, anchor: a), t: t)
                }
            }
        }
        if let hit { return hit }
        guard interior else { return nil }
        for s in subpaths.indices.reversed() where subpaths[s].isClosed {
            var outline = self
            outline.subpaths = [subpaths[s]]
            if outline.cgPath.contains(point) { return .interior(s) }
        }
        return nil
    }
}
