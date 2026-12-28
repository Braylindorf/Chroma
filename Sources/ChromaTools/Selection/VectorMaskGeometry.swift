import ChromaCore
import CoreGraphics

enum VectorMaskGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, linkedOnly: Bool = false) {
        guard (layer.vectorMask != nil || layer.effectShapeMask != nil), delta != .zero else { return }
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = apply(&layer, mapping: ImageMapping(shift), linkedOnly: linkedOnly)
    }

    @discardableResult
    static func apply(_ layer: inout Layer, mapping: ImageMapping, linkedOnly: Bool = false) -> Bool {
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
