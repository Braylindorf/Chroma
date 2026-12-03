import ChromaCore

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

    static func replacement(_ foreground: SIMD4<Float>, mode: BlendMode) -> DabInk {
        let blend: BlendMode = switch mode {
        case .hue, .saturation, .color, .luminosity: mode
        default: .color
        }
        return .replace { _, _, original in
            guard original.w > 0 else { return original }
            let target = ColorMatch.straightRGB(original)
            // BlendMath works in bounded RGB. Preserve the scale of HDR target pixels.
            let scale = max(1, target.x, target.y, target.z)
            let backdrop = SIMD3(target.x, target.y, target.z) / scale
            let pigment = SIMD3(foreground.x, foreground.y, foreground.z)
            let rgb = BlendMath.blendColor(backdrop, pigment, blend) * (scale * original.w)
            return SIMD4(rgb, original.w)
        }
    }
}
