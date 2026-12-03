import ChromaCore
import CoreGraphics
import simd

enum ImageResampler {
    static func raster(_ raster: RasterContent, source: IntRect, mapping: ImageMapping,
                       interpolation: Interpolation, area: Bool = false, clip: IntRect? = nil,
                       format: PixelFormat? = nil, sourcePlane: CGPath? = nil,
                       shouldContinue: () -> Bool = { true }) -> RasterContent? {
        let format = format ?? raster.surface.format
        if raster.surface.format == .rgba16u {
            guard format == .rgba16u else { return nil }
            return exactRaster(raster, source: source, mapping: mapping, interpolation: interpolation,
                               area: area, clip: clip, sourcePlane: sourcePlane, shouldContinue: shouldContinue)
        }
        guard format != .rgba16u else { return nil }
        // Delay conversion of a Float32 source until the resampled pixels reach the final format.
        if raster.surface.format == .rgba32f, format != .rgba32f {
            return Self.raster(raster, source: source, mapping: mapping, interpolation: interpolation,
                               area: area, clip: clip, format: .rgba32f, sourcePlane: sourcePlane,
                               shouldContinue: shouldContinue).map {
                RasterContent(surface: $0.surface.converted(to: format), offset: $0.offset)
            }
        }
        let raster = format == .rgba32f && raster.surface.format != format
            ? RasterContent(surface: raster.surface.converted(to: format), offset: raster.offset)
            : raster
        guard let content = raster.contentBounds() else { return RasterContent(format: format) }
        let input = source.intersection(content)
        guard !input.isEmpty else { return RasterContent(format: format) }
        if let delta = mapping.integerTranslation {
            let moved = content.offset(by: delta)
            if source.contains(content), clip?.contains(moved) ?? true {
                return RasterContent(surface: raster.surface.converted(to: format), offset: raster.offset + delta)
            }
            let region = clip.map { input.offset(by: delta).intersection($0) } ?? input.offset(by: delta)
            guard !region.isEmpty else { return RasterContent(format: format) }
            var result = RasterContent(format: format, at: region.origin)
            // Visit existing tiles so crops of a sparse, far-offset layer stay sparse.
            for tile in raster.surface.tiles.keys {
                guard shouldContinue() else { return nil }
                let old = TiledSurface.tileRect(tile).offset(by: raster.offset)
                    .intersection(region.offsetBy(dx: -delta.x, dy: -delta.y))
                guard !old.isEmpty else { continue }
                if raster.surface.format == .rgba32f {
                    result.writeFloatPixels(raster.readFloatPixels(in: old), in: old.offset(by: delta), selection: nil)
                } else {
                    result.write(raster.read(documentRect: old), atDocument: old.origin + delta)
                }
            }
            return result
        }

        guard let full = sourcePlane.map({ mapping.rectifiedBounds(of: input, in: $0) }) ?? mapping.bounds(of: input) else {
            return nil
        }
        let output = clip.map { full.intersection($0) } ?? full
        guard !output.isEmpty else { return RasterContent(format: format) }
        let sourceArea = Double(input.width) * Double(input.height)
        let destinationArea = Double(output.width) * Double(output.height)
        // Bound contiguous input. Sparse and very large projective transforms keep the CPU tile path.
        let contiguousLimit = Double(MetalImageResampler.contiguousPixelLimit)
        let contiguous = sourceArea <= contiguousLimit
            && sourceArea <= Double(raster.surface.tiles.count * Tile.size * Tile.size) * 4
        let boundedOutput = destinationArea <= contiguousLimit
            || ((sourcePlane != nil || mapping.affine != nil) && destinationArea <= sourceArea * 4
                && max(output.width, output.height) <= 16_384)
        if contiguous && boundedOutput {
            if format == .rgba32f {
                if let result = MetalImageResampler.shared?.renderFloatRaster(raster, source: input, output: output,
                                                                               mapping: mapping, interpolation: interpolation,
                                                                               area: area, shouldContinue: shouldContinue) {
                    return result
                }
            } else if let result = MetalImageResampler.shared?.renderRaster(raster.read(documentRect: input),
                                                                             source: input, output: output, mapping: mapping,
                                                                             interpolation: interpolation, area: area, format: format) {
                return result
            }
        }

        var affected = Set<TileCoord>()
        for tile in raster.surface.tiles.keys {
            let region = TiledSurface.tileRect(tile).offset(by: raster.offset).insetBy(dx: -2, dy: -2)
                .intersection(input)
            guard shouldContinue() else { return nil }
            guard !region.isEmpty,
                  let warped = sourcePlane.map({ mapping.rectifiedBounds(of: region, in: $0) }) ?? mapping.bounds(of: region)
            else { continue }
            let local = warped.intersection(output).offsetBy(dx: -output.x, dy: -output.y)
            guard local.width <= Tile.size * 4096, local.height <= Tile.size * 4096,
                  Double(local.width) * Double(local.height) <= Double(Tile.size * Tile.size) * 262_144 else { return nil }
            affected.formUnion(TiledSurface.tileCoords(covering: local))
        }
        var result = RasterContent(format: format, at: output.origin)
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        for tile in affected {
            guard shouldContinue() else { return nil }
            let block = TiledSurface.tileRect(tile).offset(by: output.origin).intersection(output)
            func sample(_ x: Int, _ y: Int) -> SIMD4<Float> {
                let dx = Double(x + block.x) + 0.5, dy = Double(y + block.y) + 0.5
                return resampled(x: dx, y: dy, source: input, mapping: mapping, method: method, area: area) {
                    raster.pixel(atDocument: IntPoint(x: $0, y: $1))
                }
            }
            if format == .rgba32f {
                let pixels = [SIMD4<Float>](unsafeUninitializedCapacity: block.area) { dest, count in
                    for y in 0..<block.height {
                        for x in 0..<block.width {
                            dest.initializeElement(at: y * block.width + x, to: sample(x, y))
                        }
                    }
                    count = block.area
                }
                result.writeFloatPixels(pixels, in: block, selection: nil)
                continue
            }
            var pixels = PixelBuffer(size: block.size)
            pixels.data.withUnsafeMutableBufferPointer { dest in
                for y in 0..<block.height {
                    for x in 0..<block.width {
                        let pixel = sample(x, y)
                        let i = (y * block.width + x) * 4
                        dest[i] = Float16(pixel.x)
                        dest[i + 1] = Float16(pixel.y)
                        dest[i + 2] = Float16(pixel.z)
                        dest[i + 3] = Float16(pixel.w)
                    }
                }
            }
            result.write(pixels, atDocument: block.origin)
        }
        return result
    }

    static func gray(_ input: GrayBuffer, origin: IntPoint, output: IntRect, mapping: ImageMapping,
                     interpolation: Interpolation, area: Bool = false, outside: UInt8 = 0,
                     sourcePlane: CGPath? = nil) -> GrayBuffer {
        if let delta = mapping.integerTranslation {
            let offset = origin + delta
            return input.coverage(in: output.offsetBy(dx: -offset.x, dy: -offset.y), outside: outside)
        }
        let source = input.bounds.offset(by: origin)
        var result = GrayBuffer(size: output.size, value: outside)
        guard !source.isEmpty,
              let bounds = sourcePlane.map({ mapping.rectifiedBounds(of: source, in: $0) }) ?? mapping.bounds(of: source)
        else { return result }
        let rect = output.intersection(bounds)
        guard !rect.isEmpty else { return result }
        if source.area <= 16_777_216, rect.area <= 16_777_216,
           let warped = MetalImageResampler.shared?.renderGray(input, source: source, output: rect, mapping: mapping,
                                                                interpolation: interpolation, area: area, outside: outside) {
            if rect == output { return warped }
            result.placeCoverage(warped, at: rect.origin - output.origin)
            return result
        }
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        // A nonzero outside value is the baseline, with the transformed mask over it.
        let baseline = Float(outside) / 255
        input.data.withUnsafeBufferPointer { src in
            result.data.withUnsafeMutableBufferPointer { dst in
                for y in rect.minY..<rect.maxY {
                    for x in rect.minX..<rect.maxX {
                        let value = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: source,
                                              mapping: mapping, method: method, area: area) { sx, sy in
                            let value = Float(src[(sy - origin.y) * input.width + sx - origin.x]) / 255
                            return SIMD4(value, 0, 0, 1)
                        }
                        dst[(y - output.y) * output.width + x - output.x] = coverageByte(value.x + baseline * (1 - value.w))
                    }
                }
            }
        }
        return result
    }

    static func resampled(x: Double, y: Double, source: IntRect, mapping: ImageMapping,
                          method: Interpolation, area: Bool, exact: Bool = false,
                          read: (Int, Int) -> SIMD4<Float>) -> SIMD4<Float> {
        let low = SIMD2(Double(source.minX), Double(source.minY))
        let high = SIMD2(Double(source.maxX), Double(source.maxY))
        if area {
            let a = mapping.sourcePoint(x - 0.5, y - 0.5), b = mapping.sourcePoint(x + 0.5, y + 0.5)
            let scale = b - a
            if scale.x > 1.00001 || scale.y > 1.00001 {
                let from = simd_max(a, low), to = simd_min(b, high)
                guard from.x < to.x, from.y < to.y else { return .zero }
                return areaSample(from: from, to: to, originalArea: scale.x * scale.y, read: read)
            }
        }
        guard let (point, coverage) = sampleFootprint(x: x, y: y, low: low, high: high, mapping: mapping,
                                                      permutation: method == .nearestNeighbor && mapping.isPixelPermutation)
        else { return .zero }
        return sample(point, source: source, method: method, exact: exact, read: read) * Float(coverage)
    }

    static func sampleFootprint(x: Double, y: Double, low: SIMD2<Double>, high: SIMD2<Double>,
                                mapping: ImageMapping, permutation: Bool) -> (SIMD2<Double>, Double)? {
        let p = mapping.sourcePoint(x, y)
        func inside(_ p: SIMD2<Double>) -> Bool {
            p.x >= low.x && p.y >= low.y && p.x < high.x && p.y < high.y
        }
        if permutation {
            return inside(p) ? (p, 1) : nil
        }
        // Interior pixels need one sample. Near the transformed boundary, estimate box
        // coverage from subpixels and sample the covered portion of the footprint.
        let nearEdge = [mapping.sourcePoint(x - 0.5, y - 0.5), mapping.sourcePoint(x + 0.5, y - 0.5),
                        mapping.sourcePoint(x + 0.5, y + 0.5), mapping.sourcePoint(x - 0.5, y + 0.5)]
            .contains { !inside($0) }
        if !nearEdge { return (p, 1) }
        var centroid = SIMD2<Double>.zero
        var hits = 0
        for sy in 0..<4 {
            for sx in 0..<4 {
                let point = mapping.sourcePoint(x + (Double(sx) - 1.5) / 4, y + (Double(sy) - 1.5) / 4)
                if inside(point) { centroid += point; hits += 1 }
            }
        }
        return hits > 0 ? (centroid / Double(hits), Double(hits) / 16) : nil
    }

    private static func areaSample(from a: SIMD2<Double>, to b: SIMD2<Double>, originalArea: Double,
                                   read: (Int, Int) -> SIMD4<Float>) -> SIMD4<Float> {
        var result = SIMD4<Float>.zero
        for y in Int(a.y.rounded(.down))..<Int(b.y.rounded(.up)) {
            let wy = min(b.y, Double(y + 1)) - max(a.y, Double(y))
            for x in Int(a.x.rounded(.down))..<Int(b.x.rounded(.up)) {
                let wx = min(b.x, Double(x + 1)) - max(a.x, Double(x))
                result += read(x, y) * Float(wx * wy / originalArea)
            }
        }
        return result
    }

    private static func sample(_ p: SIMD2<Double>, source: IntRect, method: Interpolation, exact: Bool,
                               read: (Int, Int) -> SIMD4<Float>) -> SIMD4<Float> {
        func edge(_ x: Int, _ y: Int) -> SIMD4<Float> {
            read(clamp(x, source.minX, source.maxX - 1), clamp(y, source.minY, source.maxY - 1))
        }
        if method == .nearestNeighbor { return edge(Int(p.x.rounded(.down)), Int(p.y.rounded(.down))) }
        let px = p.x - 0.5, py = p.y - 0.5
        let x = Int(px.rounded(.down)), y = Int(py.rounded(.down))
        let fx = Float(px - Double(x)), fy = Float(py - Double(y))
        if method == .bilinear {
            let a = edge(x, y) * (1 - fx) + edge(x + 1, y) * fx
            let b = edge(x, y + 1) * (1 - fx) + edge(x + 1, y + 1) * fx
            return a * (1 - fy) + b * fy
        }
        var total = SIMD4<Float>.zero
        var minColor = SIMD4<Float>(repeating: .infinity), maxColor = -minColor
        let wx = exact ? cubicWeights(px - Double(x)) : .zero
        let wy = exact ? cubicWeights(py - Double(y)) : .zero
        for j in -1...2 {
            for i in -1...2 {
                let value = edge(x + i, y + j)
                if exact {
                    let weight = Float(wx[i + 1] * wy[j + 1])
                    total = total.addingProduct(value, SIMD4(repeating: weight))
                } else {
                    total += value * cubic(Float(i) - fx) * cubic(Float(j) - fy)
                }
                minColor = simd_min(minColor, value)
                maxColor = simd_max(maxColor, value)
            }
        }
        total = simd_clamp(total, minColor, maxColor)
        return total.w > 0 ? total : .zero
    }

    // Factor the small negative lobes to avoid subtracting nearly equal terms near a knot.
    static func cubicWeights(_ t: Double) -> SIMD4<Double> {
        let u = 1 - t
        return SIMD4(-0.5 * t * u * u, u * (1 + t - 1.5 * t * t),
                     t * (1 + u - 1.5 * u * u), -0.5 * u * t * t)
    }

    private static func cubic(_ offset: Float) -> Float {
        let x = abs(offset)
        if x <= 1 { return ((1.5 * x - 2.5) * x) * x + 1 }
        if x < 2 { return ((-0.5 * x + 2.5) * x - 4) * x + 2 }
        return 0
    }
}
