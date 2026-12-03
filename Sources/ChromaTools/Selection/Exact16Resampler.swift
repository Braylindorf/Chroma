import CoreGraphics
import ChromaCore
import Darwin
import simd

extension ImageResampler {
    static func exactRaster(_ raster: RasterContent, source: IntRect, mapping: ImageMapping,
                            interpolation: Interpolation, area: Bool, clip: IntRect?, sourcePlane: CGPath?,
                            shouldContinue: () -> Bool) -> RasterContent? {
        if mapping.isPixelPermutation,
           let moved = raster.clippingExact16(to: source).permutingExact16(mapping) {
            return clip.map { moved.clippingExact16(to: $0) } ?? moved
        }

        func outputBounds(_ input: IntRect) -> IntRect? {
            guard !input.isEmpty else { return .zero }
            guard let warped = sourcePlane.map({ mapping.rectifiedBounds(of: input, in: $0) })
                    ?? mapping.bounds(of: input) else { return nil }
            return clip.map { warped.intersection($0) } ?? warped
        }
        let extent = raster.declaredExtent?.offset(by: raster.offset).intersection(source)
        let declared = extent.flatMap(outputBounds)
        let input = raster.planeBounds()?.intersection(source) ?? .zero
        guard let output = outputBounds(input) else { return nil }
        let origin = raster.offset
        var result = raster
        result.declaredExtent = declared.flatMap { $0.isEmpty ? nil : $0.offset(by: .zero - origin) }
        var affected = Set<TileCoord>()
        for coord in raster.surface.tiles.keys {
            guard shouldContinue() else { return nil }
            // Cubic support reaches two source pixels beyond a tile boundary.
            let region = TiledSurface.tileRect(coord).offset(by: raster.offset)
                .insetBy(dx: -2, dy: -2).intersection(input)
            guard let mapped = outputBounds(region) else { return nil }
            let local = mapped.intersection(output).offset(by: .zero - origin)
            guard Double(local.width) * Double(local.height) <= Double(Tile.size * Tile.size) * 262_144 else { return nil }
            affected.formUnion(TiledSurface.tileCoords(covering: local))
        }
        for coord in raster.surface.tiles.keys where !affected.contains(coord) { result.surface.setTile(nil, at: coord) }
        if !area, interpolation != .nearestNeighbor, !input.isEmpty, !output.isEmpty,
           max(input.width, input.height, output.width, output.height) <= 16_384,
           input.area <= MetalImageResampler.contiguousPixelLimit,
           output.area <= max(MetalImageResampler.contiguousPixelLimit, input.area * 4),
           input.area <= raster.surface.tiles.count * Tile.size * Tile.size * 4,
           let metal = MetalExact16Resampler.shared {
            var accelerated = result
            let complete = metal.render(raster, source: input, output: output, mapping: mapping,
                                        interpolation: interpolation, shouldContinue: shouldContinue) { band, sourceWords, words, flags, flagStride in
                let coordinates = TiledSurface.tileCoords(covering: band.offset(by: .zero - origin))
                    .filter { affected.contains($0) }
                nonisolated(unsafe) let packed = words
                nonisolated(unsafe) let staged = sourceWords
                nonisolated(unsafe) let fallback = flags
                _ = accelerated.surface.editIndependentTiles(at: coordinates, lanes: min(8, coordinates.count)) { coord, bytes in
                    let tile = TiledSurface.tileRect(coord).offset(by: origin)
                    let hit = tile.intersection(band)
                    let hasBaseline = raster.surface.tiles[coord] != nil
                    let target = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                    var reader = Exact16PackedReader(pixels: staged, source: input)
                    var changed = false
                    let span = MetalExact16Resampler.flagSpan
                    let pixelBytes = MemoryLayout<SIMD4<UInt16>>.stride
                    let first = hit.x - tile.x
                    let last = first + hit.width
                    let xOffset = hit.x - band.x
                    let write = hasBaseline ? tile : hit
                    for y in write.minY..<write.maxY {
                        let row = target + (y - tile.y) * Tile.size
                        if y < hit.minY || y >= hit.maxY {
                            changed = clearExact16(row, count: Tile.size) || changed
                            continue
                        }
                        if hasBaseline {
                            changed = clearExact16(row, count: first) || changed
                            changed = clearExact16(row + last, count: Tile.size - last) || changed
                        }
                        let samples = packed + (y - band.y) * band.width
                        let rowFlags = fallback + (y - band.y) * flagStride
                        let rowStart = row + first
                        let lastSample = xOffset + hit.width
                        var start = xOffset
                        // Copy adjacent GPU-only spans as a single run, and resolve only spans
                        // with flagged samples against the Double reference.
                        while start < lastSample {
                            let block = start / span
                            var end = min((block + 1) * span, lastSample)
                            if rowFlags[block] == 0 {
                                while end < lastSample, rowFlags[end / span] == 0 { end = min(end + span, lastSample) }
                                let before = rowStart + (start - xOffset)
                                let count = (end - start) * pixelBytes
                                if memcmp(before, samples + start, count) != 0 {
                                    memcpy(before, samples + start, count)
                                    changed = true
                                }
                            } else {
                                for index in start..<end {
                                    var value = samples[index]
                                    let needsCoverage = value == MetalExact16Resampler.needsCoverage
                                    if needsCoverage || value == MetalExact16Resampler.needsInterior {
                                        value = exactInterpolatedPixel(x: band.x + index, y: y, source: input,
                                                                       mapping: mapping, interpolation: interpolation,
                                                                       interior: !needsCoverage, reader: &reader)
                                    }
                                    let i = index - xOffset
                                    if value != rowStart[i] {
                                        rowStart[i] = value
                                        changed = true
                                    }
                                }
                            }
                            start = end
                        }
                    }
                    return changed
                }
            }
            if complete { return accelerated }
        }
        let coordinates = Array(affected)
        let isNearest = interpolation == .nearestNeighbor && !area
        for first in stride(from: 0, to: coordinates.count, by: 32) {
            guard shouldContinue() else { return nil }
            let batch = Array(coordinates[first..<min(first + 32, coordinates.count)])
            _ = result.surface.editIndependentTiles(at: batch, lanes: min(8, batch.count)) { coord, bytes in
                let tile = TiledSurface.tileRect(coord).offset(by: origin)
                let hit = tile.intersection(output)
                let target = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                let write = raster.surface.tiles[coord] == nil ? hit : tile
                var reader = Exact16SampleReader(raster: raster)
                var changed = false
                for y in write.minY..<write.maxY {
                    for x in write.minX..<write.maxX {
                        let index = (y - tile.y) * Tile.size + x - tile.x
                        var value = SIMD4<UInt16>.zero
                        if x >= hit.minX, x < hit.maxX, y >= hit.minY, y < hit.maxY {
                            if isNearest {
                                var words = SIMD4<UInt16>.zero
                                let sample = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: input,
                                                       mapping: mapping, method: interpolation, area: false) { sx, sy in
                                    words = reader.words(x: sx, y: sy)
                                    return SIMD4(0, 0, 0, Float(words.w) / 65535)
                                }
                                words.w = Exact16.quantize(sample.w)
                                value = words
                            } else if !area {
                                value = exactInterpolatedPixel(x: x, y: y, source: input, mapping: mapping,
                                                               interpolation: interpolation, reader: &reader)
                            } else {
                                let sample = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: input,
                                                       mapping: mapping, method: interpolation, area: area, exact: true) { sx, sy in
                                    let words = reader.words(x: sx, y: sy)
                                    let straight = SIMD4<Float>(words) / 65535
                                    let alpha = straight.w
                                    return SIMD4(straight.x * alpha, straight.y * alpha, straight.z * alpha, alpha)
                                }
                                value = Exact16.encodeAssociated(sample)
                            }
                        }
                        if value != target[index] {
                            target[index] = value
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
        return shouldContinue() ? result : nil
    }

    private static func clearExact16(_ words: UnsafeMutablePointer<SIMD4<UInt16>>, count: Int) -> Bool {
        let row = UnsafeMutableBufferPointer(start: words, count: count)
        guard row.contains(where: { $0 != .zero }) else { return false }
        memset(words, 0, count * MemoryLayout<SIMD4<UInt16>>.stride)
        return true
    }

    private static func exactInterpolatedPixel<Reader: Exact16Reader>(
        x: Int, y: Int, source: IntRect, mapping: ImageMapping, interpolation: Interpolation,
        interior: Bool = false, reader: inout Reader
    ) -> SIMD4<UInt16> {
        let dx = Double(x) + 0.5, dy = Double(y) + 0.5
        let p: SIMD2<Double>, coverage: Double
        if interior {
            p = mapping.sourcePoint(dx, dy)
            coverage = 1
        } else {
            let low = SIMD2(Double(source.minX), Double(source.minY))
            let high = SIMD2(Double(source.maxX), Double(source.maxY))
            guard let footprint = sampleFootprint(x: dx, y: dy, low: low, high: high, mapping: mapping,
                                                  permutation: false) else { return .zero }
            (p, coverage) = footprint
        }
        let centered = p - 0.5
        let base = centered.rounded(.down)
        let f = centered - base
        let i = Int(base.x), j = Int(base.y)
        func tap(_ x: Int, _ y: Int) -> SIMD4<Double> {
            let words = reader.words(x: clamp(x, source.minX, source.maxX - 1),
                                     y: clamp(y, source.minY, source.maxY - 1))
            let rgb = SIMD4<Double>(words)
            let alpha = rgb.w / 65535
            return SIMD4(rgb.x * alpha, rgb.y * alpha, rgb.z * alpha, rgb.w)
        }
        let sample: SIMD4<Double>
        if interpolation == .bilinear {
            let top = tap(i, j) * (1 - f.x) + tap(i + 1, j) * f.x
            let bottom = tap(i, j + 1) * (1 - f.x) + tap(i + 1, j + 1) * f.x
            sample = top * (1 - f.y) + bottom * f.y
        } else {
            let wx = cubicWeights(f.x), wy = cubicWeights(f.y)
            var lo = SIMD4<Double>(repeating: .infinity), hi = -lo
            var sum = SIMD4<Double>.zero
            for row in 0..<4 {
                for column in 0..<4 {
                    let value = tap(i + column - 1, j + row - 1)
                    sum += value * (wx[column] * wy[row])
                    lo = simd_min(lo, value)
                    hi = simd_max(hi, value)
                }
            }
            sample = simd_clamp(sum, lo, hi)
        }
        let alpha = UInt16(clamp((sample.w * coverage).rounded(), 0, 65535))
        guard alpha > 0 else { return .zero }
        var codes = sample * (65535 / sample.w)
        codes.w = Double(alpha)
        let rounded = simd_clamp(codes, .zero, SIMD4(repeating: 65535)).rounded(.toNearestOrAwayFromZero)
        return SIMD4<UInt16>(clamping: SIMD4<Int32>(rounded))
    }

    static func gray16(_ input: GrayMask16, origin: IntPoint, output: IntRect, mapping: ImageMapping,
                       interpolation: Interpolation, area: Bool = false, outside: UInt16) -> GrayMask16 {
        if let shift = mapping.integerTranslation {
            return input.cropped(to: output.offset(by: .zero - origin - shift), outside: outside)
        }
        let source = IntRect(origin: origin, size: input.size)
        let baseline = Float(outside) / 65535
        guard !source.isEmpty else { return GrayMask16(size: output.size, value: outside) }
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        let (u, v, translation) = mapping.inverse.columns
        let shift = SIMD2(translation.x, translation.y) / translation.z
        let dx = SIMD2(u.x, u.y) / translation.z - SIMD2(1, 0)
        let dy = SIMD2(v.x, v.y) / translation.z - SIMD2(0, 1)
        let xMagnitude = max(abs(Double(output.minX)), abs(Double(output.maxX)))
        let yMagnitude = max(abs(Double(output.minY)), abs(Double(output.maxY)))
        // A pure translation represented by an inverse homography can acquire tiny
        // scale error. Bound the pixel displacement over the entire output.
        let error = simd_abs(dx) * xMagnitude + simd_abs(dy) * yMagnitude
        let margin = 1e-7
        // A translated footprint reaches the same four taps at the same weights across
        // the interior. Keep the general coverage sampler for partially covered edges.
        let interior: IntRect
        if method == .bilinear, !area, u.z == 0, v.z == 0, error.x < margin, error.y < margin,
           abs(shift.x) < 1e12, abs(shift.y) < 1e12 {
            let x0 = Int(ceil(Double(source.minX) - shift.x + margin))
            let y0 = Int(ceil(Double(source.minY) - shift.y + margin))
            let x1 = Int(ceil(Double(source.maxX - 1) - shift.x - margin))
            let y1 = Int(ceil(Double(source.maxY - 1) - shift.y - margin))
            interior = output.intersection(IntRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0)))
        } else {
            interior = .zero
        }
        let words = input.data.withUnsafeBufferPointer { src in
            [UInt16](unsafeUninitializedCapacity: output.area) { dst, initialized in
                let width = source.width
                func edge(_ x: Int, _ y: Int) -> UInt16 {
                    let value = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: source,
                                          mapping: mapping, method: method, area: area, exact: true) { sx, sy in
                        SIMD4(Float(src[(sy - origin.y) * width + sx - origin.x]) / 65535, 0, 0, 1)
                    }
                    return Exact16.quantize(value.x + baseline * (1 - value.w))
                }
                let ix = shift.x.rounded(.down), iy = shift.y.rounded(.down)
                let fx = Float(shift.x - ix), fy = Float(shift.y - iy)
                for y in output.minY..<output.maxY {
                    let row = (y - output.y) * output.width - output.x
                    guard !interior.isEmpty, y >= interior.minY, y < interior.maxY else {
                        for x in output.minX..<output.maxX { dst[row + x] = edge(x, y) }
                        continue
                    }
                    for x in output.minX..<interior.minX { dst[row + x] = edge(x, y) }
                    let top = (y + Int(iy) - origin.y) * width + Int(ix) - origin.x
                    let bottom = top + width
                    for x in interior.minX..<interior.maxX {
                        let a = Float(src[top + x]) / 65535 * (1 - fx) + Float(src[top + x + 1]) / 65535 * fx
                        let b = Float(src[bottom + x]) / 65535 * (1 - fx) + Float(src[bottom + x + 1]) / 65535 * fx
                        dst[row + x] = Exact16.quantize(a * (1 - fy) + b * fy)
                    }
                    for x in interior.maxX..<output.maxX { dst[row + x] = edge(x, y) }
                }
                initialized = output.area
            }
        }
        return GrayMask16(size: output.size, data: words)
    }
}

private protocol Exact16Reader {
    mutating func words(x: Int, y: Int) -> SIMD4<UInt16>
}

private struct Exact16PackedReader: Exact16Reader {
    let pixels: UnsafePointer<SIMD4<UInt16>>
    let source: IntRect

    @inline(__always)
    func words(x: Int, y: Int) -> SIMD4<UInt16> {
        pixels[(y - source.y) * source.width + x - source.x]
    }
}

/// Keeps the immutable backing allocation of the last tile sampled. Adjacent taps normally share it.
private struct Exact16SampleReader: Exact16Reader {
    let raster: RasterContent
    private var last: TileCoord?
    private var storage: TileStorage?

    init(raster: RasterContent) { self.raster = raster }

    mutating func words(x: Int, y: Int) -> SIMD4<UInt16> {
        let x = x - raster.offset.x, y = y - raster.offset.y
        let coord = TileCoord(x: floorDiv(x, Tile.size), y: floorDiv(y, Tile.size))
        if coord != last {
            last = coord
            storage = raster.surface.tiles[coord]?.storage
        }
        guard let storage else { return .zero }
        let index = (y - coord.y * Tile.size) * Tile.size + x - coord.x * Tile.size
        return storage.baseAddress.assumingMemoryBound(to: SIMD4<UInt16>.self)[index]
    }
}
