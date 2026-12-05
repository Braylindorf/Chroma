import CoreGraphics
import ChromaCore
import Darwin
import Dispatch
import simd

extension ImageResampler {
    static func exactRaster(_ raster: RasterContent, source: IntRect, mapping: ImageMapping,
                            interpolation: Interpolation, area: Bool, clip: IntRect?, sourcePlane: CGPath?,
                            limits: ResampleLimits, shouldContinue: () -> Bool) -> RasterContent? {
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
        var result = RasterContent(format: .rgba16u, at: origin)
        result.declaredExtent = declared.flatMap { $0.isEmpty ? nil : $0.offset(by: .zero - origin) }
        let blocks = ResampleBlocks(source: input, output: output, mapping: mapping, limits: limits)
        let isNearest = interpolation == .nearestNeighbor && !area
        let exactMetal = blocks.usesMetal && !area && !isNearest ? MetalExact16Resampler.shared : nil
        // For compact word reductions, parallel sampling avoids initializing a second Metal pipeline.
        let areaMetal = blocks.usesMetal && area && !blocks.fitsOneBlock ? MetalImageResampler.shared : nil
        let areaSample: @Sendable (Int, Int) -> SIMD4<UInt16> = { x, y in
            var reader = Exact16SampleReader(raster: raster)
            return exactAreaPixel(x: x, y: y, source: input, mapping: mapping,
                                  interpolation: interpolation, reader: &reader)
        }
        let complete = blocks.visitAffected(by: raster, origin: origin, sourcePlane: sourcePlane,
                                            exact: true, shouldContinue: shouldContinue) { block in
            guard shouldContinue() else { return false }
            for coord in TiledSurface.tileCoords(covering: block.offset(by: .zero - origin)) {
                guard let baseline = raster.surface.tiles[coord] else { continue }
                result.surface.setTile(baseline, at: coord)
                let tile = TiledSurface.tileRect(coord).offset(by: origin)
                let hit = tile.intersection(block)
                if hit != tile {
                    clearExact16(&result, in: tile, keeping: hit)
                }
            }
            return blocks.visit(block, shouldContinue: shouldContinue) { destination, window in
                if let window {
                    guard !window.isEmpty, blocks.hasTiles(in: window, raster: raster) else {
                        clearExact16(&result, in: destination)
                        return
                    }
                    if let exactMetal, exactMetal.render(raster, source: window, output: destination, mapping: mapping,
                                                         interpolation: interpolation, shouldContinue: shouldContinue,
                                                         write: { band, inputWords, words, flags, flagStride in
                        resolveExact16Flags(in: band, source: input, window: window, mapping: mapping,
                                            interpolation: interpolation, inputWords: inputWords, words: words,
                                            flags: flags, flagStride: flagStride)
                        result.writeExact16Words(in: band, from: words)
                    }) { return }
                    if let areaMetal, areaMetal.renderExactArea(raster, source: window, output: destination,
                                                                mapping: mapping, interpolation: interpolation,
                                                                repair: areaSample, write: { result.writeExact16Words(in: destination, from: $0) }) { return }
                }
                let coordinates = TiledSurface.tileCoords(covering: destination.offset(by: .zero - origin))
                _ = result.surface.editIndependentTiles(at: coordinates, lanes: min(8, coordinates.count)) { coord, bytes in
                    let tile = TiledSurface.tileRect(coord).offset(by: origin)
                    let hit = tile.intersection(destination)
                    let target = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                    var reader = Exact16SampleReader(raster: raster)
                    var changed = false
                    for y in hit.minY..<hit.maxY {
                        var index = (y - tile.y) * Tile.size + hit.x - tile.x
                        for x in hit.minX..<hit.maxX {
                            let value: SIMD4<UInt16>
                            if isNearest {
                                var words = SIMD4<UInt16>.zero
                                let sample = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: input,
                                                       mapping: mapping, method: interpolation, area: false) { sx, sy in
                                    words = reader.words(x: sx, y: sy)
                                    return SIMD4(0, 0, 0, Float(words.w) / 65535)
                                }
                                words.w = Exact16.quantize(sample.w)
                                value = words
                            } else if area {
                                value = exactAreaPixel(x: x, y: y, source: input, mapping: mapping,
                                                        interpolation: interpolation, reader: &reader)
                            } else {
                                value = exactInterpolatedPixel(x: x, y: y, source: input, mapping: mapping,
                                                               interpolation: interpolation, reader: &reader)
                            }
                            if target[index] != value {
                                target[index] = value
                                changed = true
                            }
                            index += 1
                        }
                    }
                    return changed
                }
            }
        }
        guard complete, shouldContinue() else { return nil }
        if result.surface.tiles.count == raster.surface.tiles.count,
           result.surface.tiles.allSatisfy({ raster.surface.tiles[$0.key]?.version == $0.value.version }) {
            result.surface = raster.surface
        }
        return result
    }

    @inline(__always)
    private static func exactAreaPixel(x: Int, y: Int, source: IntRect, mapping: ImageMapping,
                                       interpolation: Interpolation, reader: inout Exact16SampleReader) -> SIMD4<UInt16> {
        let sample = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: source,
                               mapping: mapping, method: interpolation, area: true, exact: true) { sx, sy in
            let straight = SIMD4<Float>(reader.words(x: sx, y: sy)) / 65535
            let alpha = straight.w
            return SIMD4(straight.x * alpha, straight.y * alpha, straight.z * alpha, alpha)
        }
        return Exact16.encodeAssociated(sample)
    }

    private static func clearExact16(_ raster: inout RasterContent, in rect: IntRect, keeping: IntRect = .zero) {
        let local = rect.offset(by: .zero - raster.offset)
        let keep = keeping.offset(by: .zero - raster.offset)
        for coord in TiledSurface.tileCoords(covering: local) where raster.surface.tiles[coord] != nil {
            let tile = TiledSurface.tileRect(coord)
            let hit = tile.intersection(local)
            _ = raster.surface.editTileBytes(at: coord) { bytes in
                let words = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                var changed = false
                for y in hit.minY..<hit.maxY {
                    let row = words + (y - tile.y) * Tile.size
                    func clear(_ from: Int, _ to: Int) {
                        let samples = UnsafeMutableBufferPointer(start: row + (from - tile.x), count: to - from)
                        if samples.contains(where: { $0 != .zero }) {
                            samples.update(repeating: .zero)
                            changed = true
                        }
                    }
                    if y < keep.minY || y >= keep.maxY {
                        clear(hit.minX, hit.maxX)
                    } else {
                        clear(hit.minX, clamp(keep.minX, hit.minX, hit.maxX))
                        clear(clamp(keep.maxX, hit.minX, hit.maxX), hit.maxX)
                    }
                }
                return changed
            }
        }
    }

    private static func resolveExact16Flags(in band: IntRect, source: IntRect, window: IntRect, mapping: ImageMapping,
                                            interpolation: Interpolation, inputWords: UnsafePointer<SIMD4<UInt16>>,
                                            words: UnsafeMutablePointer<SIMD4<UInt16>>,
                                            flags: UnsafePointer<UInt32>, flagStride: Int) {
        nonisolated(unsafe) let staged = inputWords
        nonisolated(unsafe) let output = words
        nonisolated(unsafe) let pending = flags
        let span = MetalExact16Resampler.flagSpan
        let lanes = min(8, max(1, band.height / 16))
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            var reader = Exact16PackedReader(pixels: staged, source: window)
            for y in stride(from: lane, to: band.height, by: lanes) {
                let samples = output + y * band.width
                let rowFlags = pending + y * flagStride
                for flag in 0..<flagStride where rowFlags[flag] != 0 {
                    for x in flag * span..<min((flag + 1) * span, band.width) {
                        let value = samples[x]
                        let needsCoverage = value == MetalExact16Resampler.needsCoverage
                        if needsCoverage || value == MetalExact16Resampler.needsInterior {
                            samples[x] = exactInterpolatedPixel(x: band.x + x, y: band.y + y, source: source,
                                                                mapping: mapping, interpolation: interpolation,
                                                                interior: !needsCoverage, reader: &reader)
                        }
                    }
                }
            }
        }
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
                       interpolation: Interpolation, area: Bool = false, outside: UInt16 = 0,
                       limits: ResampleLimits = .standard) -> GrayMask16 {
        if let shift = mapping.integerTranslation {
            return input.cropped(to: output.offset(by: .zero - origin - shift), outside: outside)
        }
        let source = IntRect(origin: origin, size: input.size)
        let words = resampleMask(input.data, source: source, output: output, mapping: mapping,
                                 interpolation: interpolation, area: area, outside: outside, cropToBounds: false, limits: limits)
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
