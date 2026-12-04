// Where a shape sits in the document, and edits to that (the X, Y, W and H fields in Properties).
import ChromaCore
import CoreGraphics

/// One number of a shape's frame.
public enum ShapeFrameEdge: Sendable, CaseIterable { case x, y, width, height }

public extension ShapeContent {
    /// The longest side a frame can be given. With its stroke, the shape still fits the largest raster that is drawn.
    static let maxFrameSide: Double = 30_000

    /// The document box of the outline as drawn, transform included and stroke left out. A line's is the box between
    /// its ends, so a level line has no height.
    var frame: CGRect {
        if isLine {
            let (a, b) = documentEnds
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        }
        let path = ShapeRenderer.path(of: self)
        return path.isEmpty ? rect.standardized.applying(transform) : path.boundingBoxOfPath
    }

    /// The shape with one number of its frame changed. X and Y move it. Width and height keep its top left corner and,
    /// with `keepingAspect`, its proportions.
    func settingFrame(_ edge: ShapeFrameEdge, to value: Double, keepingAspect: Bool = false) -> ShapeContent {
        guard value.isFinite else { return self }
        var target = frame
        switch edge {
        case .x: target.origin.x = value
        case .y: target.origin.y = value
        case .width, .height:
            let side = edge == .width ? \CGSize.width : \.height, other = edge == .width ? \CGSize.height : \.width
            let size = target.size
            target.size[keyPath: side] = clamp(value, shortestSide(edge, keepingAspect: keepingAspect), Self.maxFrameSide)
            if keepingAspect, size.width > 0, size.height > 0 {
                let scaled = size[keyPath: other] * target.size[keyPath: side] / size[keyPath: side]
                target.size[keyPath: other] = clamp(scaled, isLine ? 0 : 1, Self.maxFrameSide)
            }
        }
        return fitted(in: target)
    }

    /// The least a side can be set to. A closed shape keeps a pixel each way, as drawing one does. A line can be level
    /// or upright, but not a point.
    func shortestSide(_ edge: ShapeFrameEdge, keepingAspect: Bool = false) -> Double {
        let size = frame.size, other = edge == .width ? size.height : size.width
        return isLine && other >= 1 && !(keepingAspect && size.width > 0 && size.height > 0) ? 0 : 1
    }

    /// Whether the two shapes have the same geometry to place: everything but how they look and what kind they are.
    func isPlaced(like other: ShapeContent) -> Bool {
        guard rect == other.rect, transform == other.transform else { return false }
        if case .path(let a, _) = kind, case .path(let b, _) = other.kind { return a == b }
        if kind.isCubicPath || other.kind.isCubicPath { return kind == other.kind && initialPathFillBounds == other.initialPathFillBounds }
        return true
    }
}

extension ShapeContent {
    private var isLine: Bool { if case .line = kind { true } else { false } }

    /// The ends of a line in the document.
    private var documentEnds: (CGPoint, CGPoint) {
        (rect.origin.applying(transform),
         CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y + rect.size.height).applying(transform))
    }

    /// The shape with its frame on `target`. Where its sides are upright in the document only its geometry changes, so
    /// the stroke and the corner radius keep their size. A turned or slanted shape is stretched, as Free Transform does.
    private func fitted(in target: CGRect) -> ShapeContent {
        let from = frame, t = transform
        guard from != target, abs(t.a * t.d - t.b * t.c) > 1e-12 else { return self }
        var result = self
        if isLine {
            // The end that comes first on an axis stays first on it.
            let (a, b) = documentEnds, back = t.inverted()
            let x = b.x < a.x ? (target.maxX, target.minX) : (target.minX, target.maxX)
            let y = b.y < a.y ? (target.maxY, target.minY) : (target.minY, target.maxY)
            let start = Self.settled(CGPoint(x: x.0, y: y.0).applying(back))
            let finish = Self.settled(CGPoint(x: x.1, y: y.1).applying(back))
            result.rect = CGRect(origin: start, size: CGSize(width: finish.x - start.x, height: finish.y - start.y))
            return result
        }
        let move = Self.mapping(from, to: target)
        // The same change in the shape's own coordinates.
        let local = t.concatenating(move).concatenating(t.inverted())
        if kind.isCubicPath {
            result.transform = t.concatenating(move)
            return result
        }
        if case .path(let points, let closed) = kind {
            let moved = points.map { Self.settled($0.applying(local)) }
            let xs = moved.map(\.x), ys = moved.map(\.y)
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return self }
            result.kind = .path(moved, closed: closed)
            result.rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            return result
        }
        let slack = 1e-9 * max(abs(t.a), abs(t.b), abs(t.c), abs(t.d))
        guard (abs(t.b) <= slack && abs(t.c) <= slack) || (abs(t.a) <= slack && abs(t.d) <= slack) else {
            result.transform = t.concatenating(move)
            return result
        }
        let box = rect.standardized
        let a = Self.settled(CGPoint(x: box.minX, y: box.minY).applying(local))
        let b = Self.settled(CGPoint(x: box.maxX, y: box.maxY).applying(local))
        result.rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        if case .rectangle(let radius) = kind, from.size != target.size {
            result.kind = .rectangle(cornerRadius: min(radius, min(result.rect.width, result.rect.height) / 2))
        }
        return result
    }

    /// The document mapping that takes one box to another. A side of no length only moves.
    static func mapping(_ from: CGRect, to: CGRect) -> CGAffineTransform {
        let sx = from.width > 0 ? to.width / from.width : 1, sy = from.height > 0 ? to.height / from.height : 1
        return CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: to.minX - from.minX * sx, ty: to.minY - from.minY * sy)
    }

    /// Rounds off what the arithmetic leaves behind (a fraction of a millionth of a pixel), so whole numbers stay whole.
    private static func settled(_ p: CGPoint) -> CGPoint {
        let grid = 16_777_216.0
        return CGPoint(x: (p.x * grid).rounded() / grid, y: (p.y * grid).rounded() / grid)
    }
}

package extension Layer {
    /// Why the settings of an adjustment, a fill, type or a shape can't change (nil: they can).
    var contentLockReason: String? { locks.contains(.pixels) ? "“\(name)” is locked." : nil }

    /// Why a shape's geometry can't change (nil: it can).
    var shapeLockReason: String? {
        locks.contains(.position) ? "“\(name)” is locked. Unlock its position to move or resize it." : nil
    }
}

public extension Layer {
    /// Puts an edited shape in its layer. `committed` is the layer before the edit: a linked mask goes where the shape
    /// goes from there, and a shape moved by whole pixels keeps the pixels it has.
    mutating func place(_ shape: ShapeContent, from committed: Layer?, colorSpace: CGColorSpace, format: PixelFormat) {
        guard case .shape(let old, let drawn)? = committed?.content else {
            content = .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: colorSpace, format: format))
            return
        }
        let moves = !shape.isPlaced(like: old)
        let mapping = ImageMapping(moves ? ShapeContent.mapping(old.frame, to: shape.frame) : .identity)
        if moves, let delta = mapping.integerTranslation, drawn.surface.format == format, old.moved(by: delta) == shape {
            var raster = drawn
            raster.offset = raster.offset + delta
            content = .shape(shape, rendered: raster)
        } else {
            content = .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: colorSpace, format: format, retaining: drawn))
        }
        if let original = committed?.vectorMask, original.isLinked {
            vectorMask = original
            VectorMaskGeometry.apply(&self, mapping: mapping, linkedOnly: true)
        }
        guard mask?.isLinked == true, var carried = committed?.mask else { return }
        if moves { ImageOps.mapMask(&carried, mapping: mapping, interpolation: .bilinear) }
        mask = carried
    }
}

private extension ShapeContent {
    func moved(by delta: IntPoint) -> ShapeContent {
        fitted(in: frame.offsetBy(dx: Double(delta.x), dy: Double(delta.y)))
    }
}
