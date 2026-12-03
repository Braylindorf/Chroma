import ChromaCore
import simd

/// Match against the pre-stroke color, so later dabs don't sample their own recolor or erasure.
struct SampledBrushInk: Sendable {
    let settings: SampledBrushOptions
    let start: IntPoint
    let background: SIMD4<Float>
    let foreground: SIMD4<Float>
    let protectsForeground: Bool
    let antialias: Bool
    let ink: DabInk

    func footprint(_ tip: BrushFootprint, center: IntPoint, destination: PaintDestination,
                   shouldContinue: () -> Bool) -> BrushFootprint? {
        let area = tip.rect.intersection(destination.bounds)
        let original = destination.original
        let exact = original.usesExact16Storage
        func rgb(_ x: Int, _ y: Int) -> SIMD4<Float> {
            exact ? original.matchingStraightRGB(x, y) : ColorMatch.straightRGB(original.pixel(x, y))
        }
        let reference: SIMD4<Float>
        switch settings.sampling {
        case .continuous:
            guard destination.bounds.contains(center) else { return nil }
            reference = rgb(center.x, center.y)
        case .once:
            guard destination.bounds.contains(start) else { return nil }
            reference = rgb(start.x, start.y)
        case .backgroundSwatch:
            reference = background
        }
        guard !area.isEmpty, reference.w > 0 else { return nil }
        let matcher = ColorMatch(tolerance: Float(clamp(settings.tolerance, 0, 100)) / 100, antialias: antialias)
        func match(_ x: Int, _ y: Int) -> Float {
            let pixel = rgb(x, y)
            guard pixel.w > 0 else { return 0 }
            if protectsForeground, ColorMatch.distance(pixel, foreground) <= matcher.tolerance { return 0 }
            return matcher.weight(distance: ColorMatch.distance(pixel, reference))
        }

        let weights = [Float](unsafeUninitializedCapacity: area.area) { weights, count in
            count = area.area
            func index(_ x: Int, _ y: Int) -> Int { (y - area.y) * area.width + x - area.x }
            if settings.limits == .contiguous {
                let unvisited: Float = -1
                weights.initialize(repeating: unvisited)
                ConnectedPaintRegion.visit(from: center, in: area, shouldContinue: shouldContinue) { x, y in
                    let i = index(x, y)
                    guard weights[i] == unvisited else { return false }
                    let amount = match(x, y)
                    let shape = tip.weight(x, y)
                    weights[i] = amount * shape
                    return amount == 1 && shape > 0
                }
                for i in weights.indices where weights[i] == unvisited { weights[i] = 0 }
            } else {
                weights.initialize(repeating: 0)
                for y in area.minY..<area.maxY {
                    guard shouldContinue() else { break }
                    for x in area.minX..<area.maxX { weights[index(x, y)] = match(x, y) * tip.weight(x, y) }
                }
            }
        }
        guard shouldContinue() else { return nil }
        return BrushFootprint(rect: area, kernel: tip.kernel, mask: weights)
    }

    static func replacement(_ foreground: SIMD4<Float>, mode: BlendMode, extended: Bool = false) -> DabInk {
        let blend: BlendMode = switch mode {
        case .hue, .saturation, .color, .luminosity: mode
        default: .color
        }
        return .replace { _, _, original in
            guard original.w > 0 else { return original }
            let target = ColorMatch.straightRGB(original)
            if extended && (simd_reduce_min(target) < 0 || simd_reduce_max(target) > 1
                            || simd_reduce_min(foreground) < 0 || simd_reduce_max(foreground) > 1) {
                return extendedReplacement(original, foreground, blend)
            }
            // Preserve the scale of target pixels on the bounded blend path.
            let scale = max(1, target.x, target.y, target.z)
            let backdrop = SIMD3(target.x, target.y, target.z) / scale
            let pigment = SIMD3(foreground.x, foreground.y, foreground.z)
            let rgb = BlendMath.blendColor(backdrop, pigment, blend) * (scale * original.w)
            return SIMD4(rgb, original.w)
        }
    }

    private static func extendedReplacement(_ original: SIMD4<Float>, _ foreground: SIMD4<Float>,
                                            _ mode: BlendMode) -> SIMD4<Float> {
        let alpha = Double(original.w)
        let backdrop = SIMD3(Double(original.x), Double(original.y), Double(original.z)) / alpha
        let pigment = SIMD3(Double(foreground.x), Double(foreground.y), Double(foreground.z))
        let weights = SIMD3(0.3, 0.59, 0.11)
        func withChroma(_ rgb: SIMD3<Double>, from source: SIMD3<Double>) -> SIMD3<Double> {
            let low = simd_reduce_min(rgb)
            let span = simd_reduce_max(rgb) - low
            guard span > 0 else { return .zero }
            return (rgb - low) / span * (simd_reduce_max(source) - simd_reduce_min(source))
        }
        let luma = simd_dot(mode == .luminosity ? pigment : backdrop, weights)
        let color = switch mode {
        case .hue: withChroma(pigment, from: backdrop)
        case .saturation: withChroma(backdrop, from: pigment)
        case .luminosity: backdrop
        default: pigment
        }
        let rgb = (color + luma - simd_dot(color, weights)) * alpha
        let limit = Double(Float.greatestFiniteMagnitude)
        return SIMD4(SIMD3<Float>(simd_clamp(rgb, SIMD3(repeating: -limit), SIMD3(repeating: limit))), original.w)
    }
}
