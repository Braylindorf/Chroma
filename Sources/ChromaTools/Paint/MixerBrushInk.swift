import ChromaCore
import CoreGraphics
import Observation

/// The Mixer Brush's per-document load, shared by the canvas tool and its options bar.
@MainActor @Observable
public final class MixerBrushLoad {
    enum Source { case foreground, pigment(SIMD4<Float>) }
    var source: Source = .foreground
    var pickup = SIMD4<Float>.zero

    /// The current load. Zero alpha displays an empty brush.
    public func color(foreground: RGBA) -> RGBA {
        RGBA(premultiplied: pigment(foreground: foreground))
    }

    func pigment(foreground: RGBA) -> SIMD4<Float> {
        switch source {
        case .foreground: foreground.premultiplied
        case .pigment(let pigment): pigment
        }
    }
}

/// The loaded pigment and canvas pickup are separate reservoirs, both in premultiplied Float32.
struct MixerBrushInk: Sendable {
    let settings: MixerBrushOptions
    let loadOnly: Bool
    let merged: (@Sendable () throws -> any CompositeBandSource)?
    var load: SIMD4<Float>
    private var pickup: SIMD4<Float>
    private var remaining: Float

    init(settings: MixerBrushOptions, load: SIMD4<Float>, pickup: SIMD4<Float>, loadOnly: Bool,
         merged: (@Sendable () throws -> any CompositeBandSource)?) {
        self.settings = settings
        self.load = load
        self.pickup = pickup
        self.loadOnly = loadOnly
        self.merged = merged
        remaining = Float(clamp(settings.load, 0, 1))
    }

    struct Residue: Sendable {
        let load: SIMD4<Float>
        let pickup: SIMD4<Float>
    }

    var residue: Residue {
        let capacity = Float(clamp(settings.load, 0, 1))
        let left = !loadOnly && capacity > 0 ? load * (remaining / capacity) : load
        return Residue(load: left, pickup: pickup)
    }

    mutating func dab(footprint: BrushFootprint, center: IntPoint, canvas: IntRect,
                      live: PaintImage, initial: PaintImage, composite: (any CompositeBandSource)?,
                      precise: Exact16CompositeSamples?, shouldContinue: () -> Bool) throws -> DabInk? {
        try dab {
            try Self.sample(footprint, center: center, canvas: canvas, live: live.pixel, initial: initial,
                            composite: composite, precise: precise, shouldContinue: shouldContinue)
        }
    }

    mutating func preciseDab(footprint: BrushFootprint, center: IntPoint, canvas: IntRect,
                             live: Exact16LiveStroke, initial: PaintImage, composite: Exact16CompositeSamples?,
                             shouldContinue: () -> Bool) throws -> DabInk? {
        try dab {
            try Self.sample(footprint, center: center, canvas: canvas, live: live.pixel, initial: initial,
                            composite: nil, precise: composite, shouldContinue: shouldContinue)
        }
    }

    @inline(__always)
    private mutating func dab(sample: () throws -> SIMD4<Float>) rethrows -> DabInk? {
        let wet = Float(clamp(settings.wet, 0, 1))
        if loadOnly || wet > 0 {
            let color = try sample()
            if loadOnly {
                load = color
                return nil
            }
            pickup = pickup * 0.55 + color * 0.45
        }
        let mix = Float(clamp(settings.mix, 0, 1))
        let carried = pickup * wet
        let pigment = load * remaining
        // A clean brush can still pick up wet color. Over a dry/empty area paint from the load alone.
        let canvasWeight = pigment.w == 0 ? 1 : mix * carried.w
        let color = carried * canvasWeight + pigment * (1 - canvasWeight)
        remaining = max(0, remaining - 0.035 * Float(clamp(settings.brush.flow, 0, 1)))
        return color.w > 0 ? .paint(color) : nil
    }

    private static func sample(_ footprint: BrushFootprint, center: IntPoint, canvas: IntRect, live: (Int, Int) -> SIMD4<Float>,
                               initial: PaintImage, composite: (any CompositeBandSource)?,
                               precise: Exact16CompositeSamples?,
                               shouldContinue: () -> Bool) throws -> SIMD4<Float> {
        let rect = footprint.rect.intersection(canvas)
        guard !rect.isEmpty else { return .zero }
        let step = max(1, max(rect.width, rect.height) / 7)
        // A bounded grid across the tip avoids scanning a wide brush's full footprint per dab.
        let xStart = rect.minX + min(step / 2, rect.width - 1)
        let yStart = rect.minY + min(step / 2, rect.height - 1)
        var total = SIMD4<Float>.zero
        var weight: Float = 0
        func row(_ y: Int, band: CompositeBand?) {
            for x in stride(from: xStart, to: rect.maxX, by: step) {
                let coverage = footprint.weight(x, y)
                guard coverage > 0 else { continue }
                var color = live(x, y)
                if let band {
                    color = SmudgeInk.mergedPickup(live: color, initial: initial.pixel(x, y),
                                                   composite: band.pixel(x: x, y: y), preserveExtendedColor: true)
                } else if let precise {
                    color = SmudgeInk.mergedPickup(live: color, initial: initial.pixel(x, y),
                                                  composite: precise.pixel(x, y), preserveExtendedColor: true)
                }
                total += color * coverage
                weight += coverage
            }
        }
        for y in stride(from: yStart, to: rect.maxY, by: step) {
            guard shouldContinue() else { throw CancellationError() }
            if let composite { try composite.withBand(containing: y) { row(y, band: $0) } }
            else { row(y, band: nil) }
        }
        return weight > 0 ? total / weight : live(center.x, center.y)
    }
}
