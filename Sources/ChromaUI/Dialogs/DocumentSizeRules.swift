// Size rules that New Document, Image Size and Canvas Size share.
import ChromaCore
import Foundation

/// Keeps a physical size while its resolution changes: the pixels follow, always from the size as it was entered.
/// A Resolution field applies each number as it is typed, so 300 also passes through 3 and 30. Scaling each result again
/// would round or clamp a size that no one asked for into the next one. A size in pixels keeps its pixels.
struct ResolutionScaling {
    private struct Size: Equatable {
        var width, height, resolution: Double
    }
    private var entered: Size?
    /// What the last change gave the dialog. Any other size or resolution means that something else set it.
    private var result: Size?

    /// The size `width` × `height` pixels at `old` takes at `new`. `fit` makes each side one that the dialog can keep.
    mutating func size(_ width: Double, _ height: Double, from old: Double, to new: Double, unit: LengthUnit,
                       fit: (Double) -> Double) -> (Double, Double) {
        guard unit.isPhysical, old > 0 else { return (width, height) }
        let now = Size(width: width, height: height, resolution: old)
        if result != now || entered == nil { entered = now }
        let start = entered ?? now, scale = new / start.resolution
        let scaled = Size(width: fit(start.width * scale), height: fit(start.height * scale), resolution: new)
        result = scaled
        return (scaled.width, scaled.height)
    }
}
