import ChromaCore

/// The donor and destination can be far apart. Keep each band cache with its own part of the stroke.
struct HealingComposite {
    let donor: any CompositeBandSource
    let backdrop: (any CompositeBandSource)?

    init(_ makeSource: () throws -> any CompositeBandSource, mode: HealingBrushMode) throws {
        let source = try makeSource()
        donor = source
        backdrop = mode == .normal ? (source.materializedPixels != nil ? source : try makeSource()) : nil
    }
}

struct HealingBrushInk: Sendable {
    let donor: IntPoint
    let mode: HealingBrushMode
    let merged: (@Sendable () throws -> any CompositeBandSource)?

    func dab(to destination: PaintDestination, tip: BrushFootprint, area: IntRect,
             composite: HealingComposite, shouldContinue: () -> Bool) throws -> DabInk? {
        let padding = mode == .replace ? 0 : 2 * SpotHealing.correctionStride(area)
        let sourceArea = area.insetBy(dx: -padding, dy: -padding).intersection(destination.bounds)
            .offset(by: donor).intersection(destination.bounds)
        guard !sourceArea.isEmpty, composite.donor.size == destination.bounds.size else { return nil }
        let patch = try RetouchPatch(sourceArea, source: composite.donor, shouldContinue: shouldContinue)
        if let backdrop = composite.backdrop {
            // Only the solver's boundary samples need the destination composite.
            return try dab(to: destination, tip: tip, area: area, source: { patch.pixel($0, $1) }) { x, y in
                guard shouldContinue() else { throw CancellationError() }
                var pixel = SIMD4<Float>.zero
                try backdrop.withBand(containing: y) { pixel = $0.pixel(x: x, y: y) }
                return pixel
            }
        }
        return dab(to: destination, tip: tip, area: area, source: { patch.pixel($0, $1) })
    }

    func dab(to destination: PaintDestination, tip: BrushFootprint, area: IntRect,
             source: @escaping @Sendable (Int, Int) -> SIMD4<Float>) -> DabInk {
        let original = destination.original
        return dab(to: destination, tip: tip, area: area, source: source) { original.pixel($0, $1) }
    }

    func dab(to destination: PaintDestination, tip: BrushFootprint, area: IntRect,
             source: @escaping @Sendable (Int, Int) -> SIMD4<Float>,
             texture: (@Sendable (Int, Int) -> SIMD4<Float>)? = nil,
             backdrop: (Int, Int) throws -> SIMD4<Float>) rethrows -> DabInk {
        let texture = texture ?? source
        if mode == .replace {
            let bounds = destination.bounds
            let offset = donor
            return .replace { x, y, original in
                let p = IntPoint(x: x, y: y) + offset
                return bounds.contains(p) ? texture(p.x, p.y) : original
            }
        }
        let extended = if case .raster(let raster) = destination.original { raster.surface.format == .rgba32f } else { false }
        return try SpotHealing.blend(destination: backdrop, donor: donor, tip: tip, area: area,
                                 canvas: destination.bounds, source: source, texture: texture,
                                 preserveExtendedColor: extended, clipDonor: true)
    }
}
