// Free Transform on a path, a vector mask or a shape layer's outline: what moves, where it goes and the open box.
import ChromaCore
import CoreGraphics
import simd

/// The anchors a transform moves: whole contours, or some anchors of contours that otherwise stay.
struct PathTransformScope: Sendable {
    /// The contours that move whole. Empty when `points` move.
    let contours: [Int]
    let points: Set<PathAnchorIndex>
    /// Around the contours' curves, or around the points themselves.
    let box: CGRect
    let isFlat: (x: Bool, y: Bool)
    /// Around every anchor and handle that moves. Where its corners can go, so can they.
    let controls: CGRect

    /// How long a side of the box without any length is, so that the box can be worked out. Too little to see or snap by.
    private static let leastSide = 1.0 / 512

    /// Nil for a path with nothing to move. With nothing selected, that is the whole path.
    init?(_ path: VectorPath, contours selected: Set<Int> = [], anchors: Set<PathAnchorIndex> = []) {
        var moved = selected
        if selected.isEmpty {
            moved = Set(anchors.isEmpty ? Array(path.subpaths.indices) : anchors.map(\.subpath))
        }
        let held = Dictionary(grouping: anchors, by: \.subpath).mapValues(\.count)
        let isWhole = !selected.isEmpty || held.allSatisfy { path.subpaths[$0.key].anchors.count == $0.value }
        contours = isWhole ? moved.filter { !path.subpaths[$0].anchors.isEmpty }.sorted() : []
        points = isWhole ? [] : anchors
        let taken = isWhole ? contours.flatMap { path.subpaths[$0].anchors } : anchors.map { path.subpaths[$0.subpath].anchors[$0.anchor] }
        guard !taken.isEmpty else { return nil }
        controls = boundingRect(taken.flatMap { [$0.point, $0.inHandle, $0.outHandle] })
        var box = boundingRect(taken.map(\.point))
        if isWhole {
            let curves = VectorPath.cgPath(for: contours.map { path.subpaths[$0] }).boundingBoxOfPath
            if !curves.isNull { box = boundingRect(box.corners + curves.corners) }
        }
        func isFlat(_ side: Double, beside other: Double) -> Bool { side < max(Self.leastSide, other / 1000) }
        self.isFlat = (isFlat(box.width, beside: box.height), isFlat(box.height, beside: box.width))
        self.box = box.insetBy(dx: min(0, (box.width - Self.leastSide) / 2), dy: min(0, (box.height - Self.leastSide) / 2))
    }

    /// Why the box's corners can't move on their own (nil: they can).
    var perspectiveReason: String? {
        if !points.isEmpty { return "Perspective and Distort need whole contours. Select all their anchors." }
        return isFlat.x || isFlat.y ? "A straight line can’t be distorted or put in perspective." : nil
    }
}

/// Where the corners of a box put the anchors it moves.
struct PathPlacement: Sendable {
    private enum Map {
        case affine(CGAffineTransform)
        case projective(simd_double3x3)
    }

    private let scope: PathTransformScope
    private let map: Map

    init?(_ scope: PathTransformScope, quad: [CGPoint]) {
        guard let mapping = ImageMapping(source: scope.box, quad: quad) else { return nil }
        self.scope = scope
        let sides = TransformAxes(quad)
        guard sides.isParallelogram else { map = .projective(mapping.forward); return }
        // Read off the sides, so that a move is a move and a quarter turn swaps coordinates, to the last digit.
        func exact(_ value: Double) -> Double { abs(value - value.rounded()) < 1e-9 ? value.rounded() : value }
        let width = scope.box.width, height = scope.box.height, center = scope.box.midpoint
        let moved = quad.reduce(.zero, +) * 0.25 - center
        var affine = CGAffineTransform(a: exact(sides.x.x / width), b: exact(sides.x.y / width),
                                       c: exact(sides.y.x / height), d: exact(sides.y.y / height), tx: 0, ty: 0)
        let turned = affine.isIdentity ? center : center.applying(affine)
        affine.tx = exact(center.x - turned.x + moved.x)
        affine.ty = exact(center.y - turned.y + moved.y)
        map = .affine(affine)
    }

    var isAffine: Bool { if case .affine = map { true } else { false } }

    /// `path` with what moves in its place. Perspective keeps straight segments straight and fits curves as closely as a
    /// shape's, which can add anchors.
    func callAsFunction(_ path: VectorPath) throws(ShapeProjection.Failure) -> VectorPath {
        var result = path
        switch map {
        case .affine(let affine):
            func place(_ anchor: inout PathAnchor) {
                anchor.point = anchor.point.applying(affine)
                anchor.inHandle = anchor.inHandle.applying(affine)
                anchor.outHandle = anchor.outHandle.applying(affine)
            }
            for s in scope.contours {
                for a in result.subpaths[s].anchors.indices { place(&result.subpaths[s].anchors[a]) }
            }
            for index in scope.points { place(&result.subpaths[index.subpath].anchors[index.anchor]) }
        case .projective(let matrix):
            let fitted = try ShapeProjection.project(scope.contours.map { path.subpaths[$0] }, through: matrix)
            for (s, contour) in zip(scope.contours, fitted) { result.subpaths[s] = contour }
        }
        return result
    }
}

/// The box around a path, or around its selected contours or anchors.
@MainActor
final class PathTransform: TransformBox {
    enum Target: Equatable {
        case path
        case shape(LayerID)
        case mask(LayerID)
    }

    let target: Target
    let original: VectorPath
    let scope: PathTransformScope
    /// `ctx.structureRevision` when the box opened. Once it differs, `original` is not the document's.
    let revision: Int
    private(set) var placement: PathPlacement?
    /// Takes each placement as it changes, to show it in the layer.
    private let show: (PathPlacement) -> Void
    /// The path as the canvas draws it. Fitted perspective comes from `fitting` and may trail the box.
    private var drawn: VectorPath
    private var isDrawn = true
    private let fitting = PreviewWorker<VectorPath?>("Chroma path transform preview")

    init(_ original: VectorPath, scope: PathTransformScope, target: Target, revision: Int, mode: TransformMode,
         readout: TransformReadout? = nil, show: @escaping (PathPlacement) -> Void) {
        self.original = original
        self.scope = scope
        self.target = target
        self.revision = revision
        self.show = show
        drawn = original
        super.init(source: scope.box, isFlat: scope.isFlat, projectiveRefusal: scope.perspectiveReason.map(TransformRefusal.init),
                   mode: mode, readout: readout)
    }

    var name: String { scope.points.isEmpty ? "Free Transform Path" : "Free Transform Points" }
    var snapExclusions: Set<LayerID> { if case .shape(let layer) = target { [layer] } else { [] } }
    override var refusesDistortion: Bool { projectiveRefusal != nil }
    /// A path has no pixel grid to stay on.
    override func affine(of turn: LayerTurn) -> CGAffineTransform { turn.affine(around: boundingRect(quad).midpoint) }

    @discardableResult
    override func present(_ proposed: [CGPoint], wholePixels: Bool? = nil, in ctx: any ToolContext) -> Bool {
        guard !matches(proposed, quad), let mapping = ImageMapping(source: source, quad: proposed),
              let next = PathPlacement(scope, quad: proposed) else { return false }
        if let reason = reason(next, mapping) {
            ctx.showMessage(reason)
            return false
        }
        quad = proposed
        placement = next
        isDrawn = false
        fitting.cancel()
        if !next.isAffine {
            let original = original
            fitting.submit({ try? next(original) }, deliver: { [weak self, weak ctx] path, _ in
                guard let self, let path else { return }
                drawn = path
                ctx?.invalidateOverlay()
            })
        }
        show(next)
        ctx.invalidateOverlay()
        return true
    }

    override func refusal(of mapping: ImageMapping) -> String {
        PathPlacement(scope, quad: source.corners.map(mapping.point)).flatMap { reason($0, mapping) } ?? ShapeOutlineEditor.unsupported
    }

    /// Looks only at the rectangle around all control points: where its corners can go, so can they.
    private func reason(_ placement: PathPlacement, _ mapping: ImageMapping) -> String? {
        if !placement.isAffine, let projectiveRefusal { return projectiveRefusal.reason }
        let (a, b, c) = mapping.forward.columns
        let corners = scope.controls.corners
        guard corners.allSatisfy({ a.z * $0.x + b.z * $0.y + c.z > 1e-6 * abs(c.z) }) else {
            return "The perspective horizon crosses a control point of the path."
        }
        return corners.map(mapping.point).allSatisfy { abs($0.x) < 1e9 && abs($0.y) < 1e9 } ? nil : ShapeOutlineEditor.unsupported
    }

    /// The path in the box, and whether its anchors are still the original's.
    func outline() -> (path: VectorPath, keepsAnchors: Bool) {
        if !isDrawn, let placement, placement.isAffine, let path = try? placement(original) {
            drawn = path
            isDrawn = true
        }
        return (drawn, placement?.isAffine ?? true)
    }

    func stopPreview() { fitting.cancel() }
}
