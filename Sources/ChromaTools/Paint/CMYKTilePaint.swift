import ChromaCore
import Foundation

/// One accumulation plane per touched tile. A tile participates in one lane at a time.
final class InkCoverageTile: @unchecked Sendable {
    var hasStamped = false
    var values = [Float](repeating: 0, count: Tile.size * Tile.size)
}

struct InkDab: Sendable {
    let tip: BrushFootprint
    let source: CMYKSample
    let selection: Selection?
    let cap, flow: Float
    let erase, locked: Bool

    func stamp(in overlap: IntRect, tileRect: IntRect, original: CMYKTile?, format: CMYKFormat,
               coverage: InkCoverageTile, tile: inout CMYKTile?) -> Bool {
        if original == nil && (locked || erase) { return false }
        let fresh = tile == nil
        let firstStamp = fresh && !coverage.hasStamped
        coverage.hasStamped = true
        var result = tile ?? CMYKTile(format: format)
        tile = nil
        let changed = result.editPlanes { ink, alpha in
            coverage.values.withUnsafeMutableBufferPointer { weights in
                switch format {
                case .cmyk8: return paint(UInt8.self, ink, alpha, overlap, tileRect, original, weights, firstStamp, format)
                case .cmyk16: return paint(UInt16.self, ink, alpha, overlap, tileRect, original, weights, firstStamp, format)
                }
            }
        }
        if changed || !fresh { tile = result }
        return changed
    }

    private func paint<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(
        _ type: T.Type, _ colorBytes: UnsafeMutableRawBufferPointer, _ alphaBytes: UnsafeMutableRawBufferPointer,
        _ rect: IntRect, _ tile: IntRect, _ original: CMYKTile?, _ weights: UnsafeMutableBufferPointer<Float>,
        _ firstStamp: Bool, _ format: CMYKFormat
    ) -> Bool {
        let colors = colorBytes.bindMemory(to: SIMD4<T>.self), alphas = alphaBytes.bindMemory(to: T.self)
        let plates = SIMD4<T>(clamping: source.ink)
        let maxWeight = cap * flow
        let alpha = T(clamping: Int((Float(source.alpha) * maxWeight).rounded()))
        let kernel = tip.kernel
        let hardCircle = firstStamp && selection == nil && kernel.shape == .ellipse && kernel.radius == kernel.shortRadius
            && kernel.hardness == 1 && kernel.radius >= 2 && alpha > 0
        let center = Float(tip.rect.x) + kernel.centerX - 0.5
        var changed = false
        func pixel(_ x: Int, _ y: Int, _ i: Int) {
            let old = weights[i]
            guard old < cap else { return }
            let shape = tip.weight(x, y)
            let next = old + (cap - old) * (shape * flow)
            guard next > old else { return }
            weights[i] = next
            let w = next * (selection?.coverage(x, y) ?? 1)
            guard w > 0 else { return }
            let a: T, c: SIMD4<T>
            if let original {
                let value = original.sample(at: i).painted(with: source, coverage: w, format: format, locked: locked, erase: erase)
                a = T(clamping: value.alpha)
                c = SIMD4(clamping: value.ink)
            } else {
                a = T(clamping: Int((Float(source.alpha) * w).rounded()))
                guard a > 0 else { return }
                c = plates
            }
            if alphas[i] != a || colors[i] != c {
                alphas[i] = a
                colors[i] = c
                changed = true
            }
        }
        for y in rect.minY..<rect.maxY {
            let row = (y - tile.y) * Tile.size - tile.x
            if hardCircle {
                // Interior spans have unit tip weight. Keep the half-pixel AA rim in the exact
                // footprint evaluator, including the floating-point boundary on either side.
                let dy = Float(y - tip.rect.y) + 0.5 - kernel.centerY
                let inner = kernel.radius - 0.501, outer = kernel.radius + 0.501
                guard abs(dy) <= outer else { continue }
                let radius = sqrt(max(0, outer * outer - dy * dy))
                let left = max(rect.minX, Int(floor(center - radius)))
                let right = min(rect.maxX, Int(ceil(center + radius)) + 1)
                guard right > left else { continue }
                let flat = sqrt(max(0, inner * inner - dy * dy))
                let first = clamp(Int(ceil(center - flat)), left, right)
                let last = abs(dy) < inner ? clamp(Int(floor(center + flat)) + 1, first, right) : first
                for x in left..<first { pixel(x, y, row + x) }
                if last > first {
                    let i = row + first, n = last - first
                    colors.baseAddress!.advanced(by: i).update(repeating: plates, count: n)
                    alphas.baseAddress!.advanced(by: i).update(repeating: alpha, count: n)
                    weights.baseAddress!.advanced(by: i).update(repeating: maxWeight, count: n)
                    changed = true
                }
                for x in last..<right { pixel(x, y, row + x) }
            } else {
                for x in rect.minX..<rect.maxX { pixel(x, y, row + x) }
            }
        }
        return changed
    }
}

public extension CMYKRaster {
    /// Uniform missing tiles share the exact source-over result. Other tiles blend native plates
    /// independently, including hidden ink, selection coverage and locked transparency.
    mutating func paintFill(_ rect: IntRect, sample: CMYKSample, opacity: Float, selection: Selection?,
                            locked: Bool, erase: Bool) {
        paintFill(rect, sample: sample, opacity: opacity, selection: selection, locked: locked, erase: erase, coverage: nil)
    }
}

extension CMYKRaster {
    mutating func paintFill(_ rect: IntRect, sample: CMYKSample, opacity: Float, selection: Selection?,
                            locked: Bool, erase: Bool, coverage: (@Sendable (Int, Int) -> Float)?) {
        guard !rect.isEmpty, opacity > 0, erase || sample.alpha > 0 else { return }
        let format = self.format
        let flat = CMYKSample.clear.painted(with: sample, coverage: opacity, format: format, locked: locked, erase: erase)
        let uniform = CMYKTile(format: format, filledWith: flat)
        editIndependentTiles(in: rect) { _, tileRect, tile in
            if tile == nil, flat == .clear { return false }
            let overlap = rect.intersection(tileRect)
            if tile == nil && selection == nil && coverage == nil && overlap == tileRect {
                tile = uniform
                return true
            }
            var out = tile ?? CMYKTile(format: format)
            let changed = out.editPlanes { inks, alphas in
                func blend<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_ type: T.Type) -> Bool {
                    let color = inks.bindMemory(to: SIMD4<T>.self), alpha = alphas.bindMemory(to: T.self)
                    let opaque = !locked && !erase && sample.alpha == format.maximum
                    var changed = false
                    for y in overlap.minY..<overlap.maxY {
                        var i = (y - tileRect.y) * Tile.size + overlap.x - tileRect.x
                        for x in overlap.minX..<overlap.maxX {
                            defer { i += 1 }
                            let weight = opacity * (selection?.coverage(x, y) ?? 1) * (coverage?(x, y) ?? 1)
                            guard weight > 0 else { continue }
                            let old = CMYKSample(ink: SIMD4(truncatingIfNeeded: color[i]), alpha: UInt16(alpha[i]))
                            let value = opaque && weight == 1 ? sample
                                : old.painted(with: sample, coverage: weight, format: format, locked: locked, erase: erase)
                            guard value != old else { continue }
                            color[i] = SIMD4(clamping: value.ink)
                            alpha[i] = T(clamping: value.alpha)
                            changed = true
                        }
                    }
                    return changed
                }
                switch format {
                case .cmyk8: return blend(UInt8.self)
                case .cmyk16: return blend(UInt16.self)
                }
            }
            if changed { tile = out }
            return changed
        }
    }
}
