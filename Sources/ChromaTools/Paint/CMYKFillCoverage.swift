import ChromaCore

enum CMYKFillCoverage {
    static func make(in document: Document, raster: CMYKRaster, area: IntRect,
                     seed: IntPoint, options: PaintOptions) -> FloodCoverage {
        let tolerance = clamp(options.fillTolerance, 0, 255) / 255
        let flood = FloodFill(area: area, selection: document.selection?.mask, seed: seed, tolerance: Float(tolerance))
        if options.fillSampleAllLayers {
            var source = MergedBands(document: document, area: area)
            let start = seed - area.origin
            let reference = source.sample(start.x, start.y)
            return flood.coverage(contiguous: options.fillContiguous, antialias: options.fillAntiAlias) { x, y in
                let pixel = source.sample(x, y)
                return max(ColorMatch.distance(reference.ink, pixel.ink), abs(reference.alpha - pixel.alpha))
            }
        }

        let reference = raster.sample(at: seed)
        let maximum = UInt32(raster.format.maximum)
        let referenceCodes = SIMD4<Int64>(clamping: associatedCodes(reference))
        let range = Double(maximum * maximum)
        return flood.coverage(contiguous: options.fillContiguous, antialias: options.fillAntiAlias) { x, y in
            let point = IntPoint(x: x + area.x, y: y + area.y)
            let sample = raster.sample(at: point)
            if sample == reference || (sample.alpha == 0 && reference.alpha == 0) { return 0 }
            if flood.tolerance == 0 && !options.fillAntiAlias { return 1 }

            let plateDiff = SIMD4<Int64>(clamping: associatedCodes(sample)) &- referenceCodes
            let alphaDiff = abs(Int64(sample.alpha) - Int64(reference.alpha)) * Int64(maximum)
            let distance = max(abs(plateDiff.x), abs(plateDiff.y), abs(plateDiff.z), abs(plateDiff.w), alphaDiff)
            let normalized = Double(distance) / range
            let rounded = Float(normalized)
            // Preserve which side of the threshold the exact codes are on when Float32 ties.
            return rounded == flood.tolerance && normalized > tolerance ? rounded.nextUp : rounded
        }
    }

    /// Associated numerators at the native depth. UInt16 products fit in UInt32.
    @inline(__always)
    private static func associatedCodes(_ sample: CMYKSample) -> SIMD4<UInt32> {
        SIMD4<UInt32>(truncatingIfNeeded: sample.ink) &* UInt32(sample.alpha)
    }

    /// A scanline flood can revisit adjacent rows. Reuse a few bands and keep sample
    /// storage proportional to the width, independent of the height of the fill.
    private struct MergedBands {
        let document: Document
        let area: IntRect
        private static let rowsPerBand = 8
        private var cache = [Band?](repeating: nil, count: 4)

        private struct Band {
            let start: Int
            let rows: [[AssociatedInks]]
        }

        init(document: Document, area: IntRect) {
            self.document = document
            self.area = area
        }

        mutating func sample(_ x: Int, _ y: Int) -> AssociatedInks {
            let band = y / Self.rowsPerBand
            let slot = band % cache.count
            let start = band * Self.rowsPerBand
            if let cached = cache[slot], cached.start == start { return cached.rows[y - start][x] }
            let rows = (start..<min(start + Self.rowsPerBand, area.height)).map { row in
                document.mergedInkRow(at: .init(x: area.x, y: area.y + row), width: area.width)
            }
            cache[slot] = Band(start: start, rows: rows)
            return rows[y - start][x]
        }
    }
}
