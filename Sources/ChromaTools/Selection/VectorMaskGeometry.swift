import ChromaCore
import CoreGraphics

enum VectorMaskGeometry {
    static func translate(_ layer: inout Layer, by delta: IntPoint, linkedOnly: Bool = false) {
        guard layer.vectorMask != nil, delta != .zero else { return }
        let shift = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = apply(&layer, mapping: ImageMapping(shift), linkedOnly: linkedOnly)
    }

    @discardableResult
    static func apply(_ layer: inout Layer, mapping: ImageMapping, linkedOnly: Bool = false) -> Bool {
        guard let mask = layer.vectorMask, !linkedOnly || mask.isLinked else { return true }
        let mapped = mapping.affine.map { mask.applying($0) } ?? mask.applying(mapping.forward)
        guard let mapped else { return false }
        layer.vectorMask = mapped
        return true
    }
}
