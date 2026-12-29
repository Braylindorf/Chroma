import ChromaCore
import CoreGraphics

enum VectorMaskGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, linkedOnly: Bool = false) {
        guard delta != .zero,
              layer.vectorMask != nil || layer.effectShapeMask != nil || layer.psdReferencePoint != nil else { return }
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = apply(&layer, mapping: ImageMapping(shift), linkedOnly: linkedOnly)
    }

    @discardableResult
    static func apply(_ layer: inout Layer, mapping: ImageMapping, linkedOnly: Bool = false) -> Bool {
        // These are whole-layer mappings. An imported pivot moves even when the mask stays put.
        if let point = layer.psdReferencePoint {
            let moved = mapping.point(CGPoint(x: point.x, y: point.y))
            guard moved.x.isFinite, moved.y.isFinite else { return false }
            layer.psdReferencePoint = SIMD2(moved.x, moved.y)
        }
        if let mask = layer.vectorMask, !linkedOnly || mask.isLinked {
            let mapped = mapping.affine.map { mask.applying($0) } ?? mask.applying(mapping.forward)
            guard let mapped else { return false }
            layer.vectorMask = mapped
        }
        if let shape = layer.effectShapeMask {
            layer.effectShapeMask = mapping.affine.map { shape.applying($0) } ?? shape.applying(mapping.forward)
        }
        return true
    }

    /// Bends a linked mask.
    static func bend(_ layer: inout Layer, by surface: WarpSurface) -> Bool {
        if let point = layer.psdReferencePoint, surface.reachable.contains(CGPoint(x: point.x, y: point.y)) {
            let source = surface.source
            let uv = (point - SIMD2(source.minX, source.minY)) / SIMD2(source.width, source.height)
            layer.psdReferencePoint = surface.point(uv)
        }
        if let mask = layer.vectorMask, mask.isLinked {
            guard let bent = try? surface.bend(mask) else { return false }
            layer.vectorMask = bent
        }
        if let shape = layer.effectShapeMask {
            layer.effectShapeMask = try? surface.bend(shape)
        }
        return true
    }
}
