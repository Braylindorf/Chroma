import ChromaCore

enum RedEye {
    static func correct(_ region: IntRect, destination: PaintDestination, options: PaintOptions,
                        layer: inout Layer, cancellation: RetouchCancellation) -> IntRect? {
        let pupil = Float(clamp(options.redEyePupilSize, 0, 1))
        let darken = Float(clamp(options.redEyeDarkenAmount, 0, 1))
        let click = region.area == 1
        let center = IntPoint(x: region.x + region.width / 2, y: region.y + region.height / 2)
        let radius = click ? 8 + Int(40 * pupil) : 128
        let limit = IntRect(x: center.x - radius, y: center.y - radius, width: radius * 2 + 1, height: radius * 2 + 1)
        let search = (click ? limit : region.intersection(limit)).intersection(destination.bounds)
        guard !search.isEmpty, !cancellation.isCancelled else { return nil }

        let original = destination.original
        var candidate: IntPoint?
        var nearest = Int.max
        var strengths = GrayBuffer(size: search.size)
        var exactWeights = original.usesExact16Storage || destination.usesFloat32RGB ? [Float](repeating: 0, count: search.area) : []
        strengths.data.withUnsafeMutableBufferPointer { strengths in
            for y in search.minY..<search.maxY {
                guard !cancellation.isCancelled else { return }
                for x in search.minX..<search.maxX {
                    let dx = x - center.x, dy = y - center.y
                    let distance = dx * dx + dy * dy
                    if click, distance > radius * radius { continue }
                    let color = ColorMatch.straightRGB(original.pixel(x, y))
                    let excess = color.x - max(color.y, color.z)
                    let dominance = excess / max(color.x, 0.001)
                    guard color.w > 0, excess > 0.08, dominance > 0.24 else { continue }
                    let weight = clamp((dominance - 0.24) * 6, 0, 1) * clamp((excess - 0.08) * 10, 0, 1)
                    let i = (y - search.y) * search.width + x - search.x
                    if exactWeights.isEmpty {
                        strengths[i] = max(1, UInt8(weight * 255))
                    } else {
                        strengths[i] = 255
                        exactWeights[i] = weight
                    }
                    if distance < nearest, (destination.selection?[x, y] ?? 255) > 0 {
                        nearest = distance
                        candidate = IntPoint(x: x, y: y)
                    }
                }
            }
        }

        guard let seed = candidate, !cancellation.isCancelled else { return nil }
        let extent = max(2, Int(Float(max(search.width, search.height)) * (0.15 + 0.35 * pupil)))
        let pupilBounds = IntRect(x: seed.x - extent, y: seed.y - extent, width: extent * 2 + 1, height: extent * 2 + 1)
            .intersection(search)
        var coverage = GrayBuffer(size: search.size)
        coverage.data.withUnsafeMutableBufferPointer { coverage in
            ConnectedPaintRegion.visit(from: seed, in: pupilBounds,
                                       shouldContinue: { !cancellation.isCancelled }) { x, y in
                let i = (y - search.y) * search.width + x - search.x
                guard coverage[i] == 0, strengths.data[i] > 0 else { return false }
                coverage[i] = strengths.data[i]
                return true
            }
        }
        return destination.retouch(&layer, region: pupilBounds, cancellation: cancellation) { x, y, pixel, selected in
            let i = (y - search.y) * search.width + x - search.x
            let marked = coverage.data[i]
            let weight = exactWeights.isEmpty ? Float(marked) / 255 : (marked == 0 ? 0 : exactWeights[i])
            let k = weight * selected
            guard k > 0 else { return pixel }
            // Base the new gray on the unaffected channels. White catchlights have no red excess.
            let gray = ((pixel.y + pixel.z) * 0.5 + max(0, pixel.x - max(pixel.y, pixel.z)) * 0.1) * (1 - darken)
            let neutral = SIMD4(gray, gray, gray, pixel.w)
            return pixel + (neutral - pixel) * k
        }
    }
}
