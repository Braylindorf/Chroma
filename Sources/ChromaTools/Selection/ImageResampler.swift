import ChromaCore
import CoreGraphics
import simd

enum ImageResampler {
    static func raster(_ raster: RasterContent, source: IntRect, mapping: ImageMapping,
                       interpolation: Interpolation, area: Bool = false, clip: IntRect? = nil,
                       format: PixelFormat? = nil, sourcePlane: CGPath? = nil,
                       limits: ResampleLimits = .standard, shouldContinue: () -> Bool = { true }) -> RasterContent? {
        guard shouldContinue() else { return nil }
        let format = format ?? raster.surface.format
        if raster.surface.format == .rgba16u {
            guard format == .rgba16u else { return nil }
            return exactRaster(raster, source: source, mapping: mapping, interpolation: interpolation,
                               area: area, clip: clip, sourcePlane: sourcePlane, limits: limits,
                               shouldContinue: shouldContinue)
        }
        guard format != .rgba16u else { return nil }
        // Sample from the native Float32 values if either side needs that precision.
        let floatSampling = raster.surface.format == .rgba32f || format == .rgba32f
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
                if floatSampling {
                    raster.readFloatPixels(in: old).withUnsafeBufferPointer {
                        result.writeResampledFloats($0, stride: old.width, in: old.offset(by: delta))
                    }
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
        let blocks = ResampleBlocks(source: input, output: output, mapping: mapping, limits: limits)
        var result = RasterContent(format: format, at: output.origin)
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        let metal = blocks.usesMetal ? MetalImageResampler.shared : nil
        let sample: @Sendable (Int, Int) -> SIMD4<Float> = { x, y in
            resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: input,
                      mapping: mapping, method: method, area: area) {
                raster.pixel(atDocument: IntPoint(x: $0, y: $1))
            }
        }
        let complete = blocks.visitAffected(by: raster, origin: output.origin, sourcePlane: sourcePlane,
                                            exact: false, shouldContinue: shouldContinue) { block in
            blocks.visit(block, shouldContinue: shouldContinue) { destination, window in
                if let window {
                    guard !window.isEmpty, blocks.hasTiles(in: window, raster: raster) else { return }
                    if let metal {
                        if floatSampling {
                            if metal.renderFloats(raster, source: window, output: destination, mapping: mapping,
                                                  interpolation: interpolation, area: area,
                                                  into: &result, repair: sample) { return }
                        } else if let pixels = metal.render(raster.read(documentRect: window), source: window,
                                                            output: destination, mapping: mapping,
                                                            interpolation: interpolation, area: area,
                                                            repair: sample) {
                            result.write(pixels, atDocument: destination.origin)
                            return
                        }
                    }
                }
                let sampled: [SIMD4<Float>]
                if let window {
                    sampled = raster.readFloatPixels(in: window).withUnsafeBufferPointer { buffer in
                        nonisolated(unsafe) let pixels = buffer.baseAddress!
                        return ResampleBlocks.samples(in: destination) { x, y in
                            resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: input,
                                      mapping: mapping, method: method, area: area) { sx, sy in
                                pixels[(sy - window.y) * window.width + sx - window.x]
                            }
                        }
                    }
                } else {
                    sampled = ResampleBlocks.samples(in: destination, sample)
                }
                if floatSampling {
                    sampled.withUnsafeBufferPointer { result.writeResampledFloats($0, stride: destination.width, in: destination) }
                } else {
                    let data = [Float16](unsafeUninitializedCapacity: destination.area * 4) { dest, count in
                        for (i, pixel) in sampled.enumerated() {
                            dest.initializeElement(at: i * 4, to: Float16(pixel.x))
                            dest.initializeElement(at: i * 4 + 1, to: Float16(pixel.y))
                            dest.initializeElement(at: i * 4 + 2, to: Float16(pixel.z))
                            dest.initializeElement(at: i * 4 + 3, to: Float16(pixel.w))
                        }
                        count = destination.area * 4
                    }
                    let pixels = PixelBuffer(width: destination.width, height: destination.height, data: data)
                    result.write(pixels, atDocument: destination.origin)
                }
            }
        }
        return complete && shouldContinue() ? result : nil
    }

    static func gray(_ input: GrayBuffer, origin: IntPoint, output: IntRect, mapping: ImageMapping,
                     interpolation: Interpolation, area: Bool = false, outside: UInt8 = 0,
                     sourcePlane: CGPath? = nil, limits: ResampleLimits = .standard) -> GrayBuffer {
        if let delta = mapping.integerTranslation {
            let offset = origin + delta
            return input.coverage(in: output.offset(by: .zero - offset), outside: outside)
        }
        let source = input.bounds.offset(by: origin)
        let data = resampleMask(input.data, source: source, output: output, mapping: mapping,
                                interpolation: interpolation, area: area, outside: outside,
                                sourcePlane: sourcePlane, limits: limits)
        return GrayBuffer(width: output.width, height: output.height, data: data)
    }

    static func resampleMask<Code: FixedWidthInteger & UnsignedInteger & Sendable>(
        _ input: [Code], source: IntRect, output: IntRect, mapping: ImageMapping, interpolation: Interpolation,
        area: Bool, outside: Code, sourcePlane: CGPath? = nil, cropToBounds: Bool = true, limits: ResampleLimits
    ) -> [Code] {
        var result = [Code](repeating: outside, count: output.area)
        guard !source.isEmpty else { return result }
        let rect: IntRect
        if cropToBounds {
            guard let bounds = sourcePlane.map({ mapping.rectifiedBounds(of: source, in: $0) })
                ?? mapping.bounds(of: source) else { return result }
            rect = output.intersection(bounds)
        } else {
            rect = output
        }
        guard !rect.isEmpty else { return result }
        let blocks = ResampleBlocks(source: source, output: rect, mapping: mapping, limits: limits)
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        let maximum = Float(Code.max)
        let baseline = Float(outside) / maximum
        let metal = blocks.usesMetal ? MetalImageResampler.shared : nil
        input.withUnsafeBufferPointer { buffer in
            nonisolated(unsafe) let src = buffer.baseAddress!
            let sample: @Sendable (Int, Int) -> Code = { x, y in
                let value = resampled(x: Double(x) + 0.5, y: Double(y) + 0.5, source: source,
                                      mapping: mapping, method: method, area: area,
                                      exact: Code.self == UInt16.self) { sx, sy in
                    let code = src[(sy - source.y) * source.width + sx - source.x]
                    return SIMD4(Float(code) / maximum, 0, 0, 1)
                }
                let gray = clamp(value.x + baseline * (1 - value.w), 0, 1)
                return Code((gray * maximum).rounded())
            }
            result.withUnsafeMutableBufferPointer { dst in
                let side = blocks.blockSide
                for y in stride(from: rect.minY, to: rect.maxY, by: side) {
                    for x in stride(from: rect.minX, to: rect.maxX, by: side) {
                        let block = IntRect(x: x, y: y, width: min(side, rect.maxX - x),
                                            height: min(side, rect.maxY - y))
                        _ = blocks.visit(block) { destination, window in
                            if window?.isEmpty == true { return }
                            let samples = window.flatMap { window in
                                metal?.renderMask(src, source: source, window: window, output: destination,
                                                  mapping: mapping, interpolation: interpolation, area: area,
                                                  outside: outside, repair: sample)
                            } ?? ResampleBlocks.samples(in: destination, sample)
                            samples.withUnsafeBufferPointer { pixels in
                                for row in 0..<destination.height {
                                    let i = (destination.y - output.y + row) * output.width + destination.x - output.x
                                    (dst.baseAddress! + i).update(from: pixels.baseAddress! + row * destination.width,
                                                                 count: destination.width)
                                }
                            }
                        }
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
        if inside(mapping.sourcePoint(x - 0.5, y - 0.5)), inside(mapping.sourcePoint(x + 0.5, y - 0.5)),
           inside(mapping.sourcePoint(x + 0.5, y + 0.5)), inside(mapping.sourcePoint(x - 0.5, y + 0.5)) {
            return (p, 1)
        }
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

    static func sample(_ p: SIMD2<Double>, source: IntRect, method: Interpolation, exact: Bool,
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

extension RasterContent {
    /// Convert Float32 samples only as they reach the destination tiles.
    mutating func writeResampledFloats(_ pixels: UnsafeBufferPointer<SIMD4<Float>>, stride: Int, in rect: IntRect) {
        if surface.format == .rgba32f {
            writeFloatPixels(pixels, stride: stride, in: rect)
            return
        }
        let format = surface.format
        let local = rect.offset(by: .zero - offset)
        let coords = TiledSurface.tileCoords(covering: local)
        nonisolated(unsafe) let source = pixels.baseAddress!
        _ = surface.editIndependentTiles(at: coords, lanes: min(8, max(1, coords.count / 4))) { coord, bytes in
            let tile = TiledSurface.tileRect(coord)
            let hit = tile.intersection(local)
            var changed = false
            for y in hit.minY..<hit.maxY {
                let row = source + (y - local.y) * stride + hit.x - local.x
                var index = (y - tile.y) * Tile.size + hit.x - tile.x
                for x in 0..<hit.width {
                    var bits: UInt64 = 0
                    withUnsafeMutableBytes(of: &bits) {
                        PixelConversion.write(row[x], to: $0.baseAddress!, at: 0, format: format)
                    }
                    let destination = bytes + index * format.bytesPerPixel
                    if format == .rgba8 {
                        let code = UInt32(truncatingIfNeeded: bits)
                        if destination.load(as: UInt32.self) != code {
                            destination.storeBytes(of: code, as: UInt32.self)
                            changed = true
                        }
                    } else if destination.load(as: UInt64.self) != bits {
                        destination.storeBytes(of: bits, as: UInt64.self)
                        changed = true
                    }
                    index += 1
                }
            }
            return changed
        }
    }
}
