import ChromaCore
import CoreGraphics

/// Manipulates an affine box in the source axes, so all eight handles keep working after rotation or reflection.
struct AffineBoxDrag {
    enum Handle {
        case move, rotate, scale(Int)
    }

    let start: CGPoint
    let quad: [CGPoint]
    let handle: Handle
    var lastPoint: CGPoint?

    static func handles(for quad: [CGPoint], in viewport: Viewport) -> (scale: [CGPoint], rotate: CGPoint) {
        // Apply pixel aspect before measuring the rotation stem in screen points.
        let stretch = CGAffineTransform(scaleX: viewport.pixelAspect, y: 1)
        let rotate = TransformPreview.rotationHandle(for: quad.map { $0.applying(stretch) }, zoom: viewport.zoom)
        return (BoxHandles.points(quad), rotate.applying(stretch.inverted()))
    }

    static func hit(_ point: CGPoint, quad: [CGPoint], in viewport: Viewport) -> Handle {
        let handles = handles(for: quad, in: viewport)
        let stretch = CGAffineTransform(scaleX: viewport.pixelAspect, y: 1)
        let p = point.applying(stretch)
        if let index = BoxHandles.hit(p, among: handles.scale.map { $0.applying(stretch) }, zoom: viewport.zoom) {
            return .scale(index)
        }
        if BoxHandles.hit(p, among: [handles.rotate.applying(stretch)], zoom: viewport.zoom) != nil {
            return .rotate
        }
        return closedPath(quad).contains(point) ? .move : .rotate
    }

    func update(to point: CGPoint, source: IntRect, modifiers: ToolModifiers) -> [CGPoint] {
        let delta = point - start
        guard delta != .zero else { return quad }
        switch handle {
        case .move:
            let onPixelGrid = ImageMapping(source: source, quad: quad)?.isPixelPermutation == true
            let offset = onPixelGrid ? CGPoint(x: delta.x.rounded(), y: delta.y.rounded()) : delta
            return quad.map { $0 + offset }
        case .rotate:
            let center = (quad[0] + quad[2]) * 0.5
            let from = start - center, to = point - center
            guard to.length > 0.001 else { return quad }
            var angle = atan2(to.y, to.x) - atan2(from.y, from.x)
            if modifiers.contains(.shift) {
                let step = Double.pi / 12
                let edge = quad[1] - quad[0]
                let current = atan2(edge.y, edge.x)
                angle = ((angle + current) / step).rounded() * step - current
            }
            let rotation = CGAffineTransform(rotationAngle: angle)
            let result = quad.map { center + ($0 - center).applying(rotation) }
            // An odd-by-even box has a half-pixel offset after a quarter turn about its center.
            // Align unit right-angle turns to the pixel grid so they can copy whole samples.
            let x = (result[1] - result[0]) * (1 / CGFloat(source.width))
            let y = (result[3] - result[0]) * (1 / CGFloat(source.height))
            if [x.x, x.y, y.x, y.y].allSatisfy({ abs($0 - $0.rounded()) < 1e-10 }),
               abs(x.length - 1) < 1e-10, abs(y.length - 1) < 1e-10 {
                let origin = result[0]
                let offset = CGPoint(x: origin.x.rounded() - origin.x, y: origin.y.rounded() - origin.y)
                return result.map { $0 + offset }
            }
            return result
        case .scale(let index):
            return scale(index, delta: delta, source: source, modifiers: modifiers)
        }
    }

    private func scale(_ index: Int, delta: CGPoint, source: IntRect, modifiers: ToolModifiers) -> [CGPoint] {
        guard let mapping = ImageMapping(source: source, quad: quad) else { return quad }
        let rect = source.cgRect
        let handles = BoxHandles.points(rect.corners)
        let origin = handles[index]
        let anchor = modifiers.contains(.option) ? rect.midpoint : handles[(index + 4) % 8]
        let start = BoxHandles.points(quad)[index]
        let target = start + delta
        let offset = mapping.sourcePoint(target.x, target.y) - mapping.sourcePoint(start.x, start.y)
        let corner = index.isMultiple(of: 2)
        var sx = corner || index == 3 || index == 7 ? 1 + offset.x / (origin.x - anchor.x) : 1
        var sy = corner || index == 1 || index == 5 ? 1 + offset.y / (origin.y - anchor.y) : 1
        if corner, modifiers.contains(.shift) {
            let magnitude = max(abs(sx), abs(sy))
            sx = copysign(magnitude, sx)
            sy = copysign(magnitude, sy)
        }
        // Keep the axes invertible at the crossing, including if the pointer is released there.
        let minX = 0.001 / quad[0].distance(to: quad[1])
        let minY = 0.001 / quad[0].distance(to: quad[3])
        sx = copysign(max(abs(sx), minX), sx)
        sy = copysign(max(abs(sy), minY), sy)
        return rect.corners.map {
            mapping.point(CGPoint(x: anchor.x + ($0.x - anchor.x) * sx,
                                  y: anchor.y + ($0.y - anchor.y) * sy))
        }
    }

    static func resizeDirection(_ index: Int, quad: [CGPoint], in viewport: Viewport) -> Int {
        let handles = BoxHandles.points(quad)
        let direction = handles[index] - handles[(index + 4) % 8]
        let angle = atan2(direction.y, direction.x * viewport.pixelAspect) + viewport.normalizedRotation
        return (Int((angle / (.pi / 4)).rounded()) + 8) % 4
    }
}
