import ChromaCore
import CoreGraphics

enum ContentAwarePlacement {
    static func bounds(of source: IntRect, mapping: ImageMapping, canvas: IntRect) throws -> IntRect {
        let quad = source.cgRect.corners.map(mapping.point)
        guard min(quad[0].distance(to: quad[1]), quad[0].distance(to: quad[3])) >= 1 - 1e-8,
              let full = mapping.bounds(of: source) else { throw ContentAwareError.dropTooSmall }
        try ContentAwareMask.checkSize(full)
        let hit = full.intersection(canvas)
        guard !hit.isEmpty, !closedPath(quad).intersection(CGPath(rect: canvas.cgRect, transform: nil)).isEmpty else {
            throw ContentAwareError.dropOutsideCanvas
        }
        return hit
    }

    /// Samples selection-weighted associated color and coverage with the same footprint.
    /// Normalizing by coverage lets the existing blend apply the selection once.
    static func resample(_ lifted: ContentAwarePixels, source: ContentAwareMask, mapping: ImageMapping,
                         into hit: IntRect, cancellation: RetouchCancellation) throws
        -> (ContentAwareMask, ContentAwarePixels) {
        var coverage = GrayBuffer(size: hit.size)
        var values = [SIMD4<Float>](repeating: .zero, count: hit.area)
        if mapping.isPixelPermutation {
            for y in hit.minY..<hit.maxY {
                try cancellation.check()
                for x in hit.minX..<hit.maxX {
                    let p = mapping.sourcePoint(Double(x) + 0.5, Double(y) + 0.5)
                    let sx = Int(p.x.rounded(.down)), sy = Int(p.y.rounded(.down))
                    coverage[x - hit.x, y - hit.y] = source[sx, sy]
                    values[(y - hit.y) * hit.width + x - hit.x] = lifted[sx, sy]
                }
            }
        } else {
            let input = try Prefilter(lifted, source: source, mapping: mapping, cancellation: cancellation)
            for y in hit.minY..<hit.maxY {
                try cancellation.check()
                for x in hit.minX..<hit.maxX {
                    let p = Double(x) + 0.5, q = Double(y) + 0.5
                    let weight = ImageResampler.resampled(x: p, y: q, source: input.rect, mapping: input.mapping,
                                                         method: .bilinear, area: false, read: input.weight).x
                    let code = coverageByte(weight)
                    guard code > 0 else { continue }
                    coverage[x - hit.x, y - hit.y] = code
                    let color = ImageResampler.resampled(x: p, y: q, source: input.rect, mapping: input.mapping,
                                                         method: .bilinear, area: false, read: input.color)
                    values[(y - hit.y) * hit.width + x - hit.x] = color / weight
                }
            }
        }
        return (ContentAwareMask(rect: hit, coverage: coverage), ContentAwarePixels(rect: hit, values: values))
    }

    /// Area-filter only the shrinking source axes, before rotation. The remaining map uses
    /// bilinear reconstruction, including along an axis that enlarges in the same drop.
    private struct Prefilter {
        let rect: IntRect
        let mapping: ImageMapping
        let weight: (Int, Int) -> SIMD4<Float>
        let color: (Int, Int) -> SIMD4<Float>

        init(_ lifted: ContentAwarePixels, source: ContentAwareMask, mapping: ImageMapping,
             cancellation: RetouchCancellation) throws {
            let original = source.rect
            let quad = original.cgRect.corners.map(mapping.point)
            let width = min(original.width, max(1, Int((quad[0].distance(to: quad[1]) + 1e-8).rounded(.down))))
            let height = min(original.height, max(1, Int((quad[0].distance(to: quad[3]) + 1e-8).rounded(.down))))
            func sourceWeight(_ x: Int, _ y: Int) -> SIMD4<Float> { SIMD4(repeating: Float(source[x, y]) / 255) }
            func sourceColor(_ x: Int, _ y: Int) -> SIMD4<Float> { lifted[x, y] * sourceWeight(x, y).x }
            guard width < original.width || height < original.height else {
                self.rect = original
                self.mapping = mapping
                self.weight = sourceWeight
                self.color = sourceColor
                return
            }
            let rect = IntRect(x: 0, y: 0, width: width, height: height)
            guard let reduce = ImageMapping(source: original, quad: rect.cgRect.corners),
                  let place = ImageMapping(source: rect, quad: quad) else { throw ContentAwareError.dropTooSmall }
            var colors = [SIMD4<Float>](repeating: .zero, count: rect.area)
            var weights = [Float](repeating: 0, count: rect.area)
            for y in 0..<height {
                try cancellation.check()
                for x in 0..<width {
                    let p = Double(x) + 0.5, q = Double(y) + 0.5
                    colors[y * width + x] = ImageResampler.resampled(x: p, y: q, source: original, mapping: reduce,
                                                                     method: .bilinear, area: true, read: sourceColor)
                    weights[y * width + x] = ImageResampler.resampled(x: p, y: q, source: original, mapping: reduce,
                                                                      method: .bilinear, area: true, read: sourceWeight).x
                }
            }
            self.rect = rect
            self.mapping = place
            self.color = { colors[$1 * width + $0] }
            self.weight = { SIMD4(repeating: weights[$1 * width + $0]) }
        }
    }
}
