// Select ▸ Color Range: the colors a person samples, and the coverage they give each pixel of an image.
import ChromaCore
import simd

/// The colors Color Range adds and removes, oldest first, as straight document codes.
package struct ColorRangeSamples: Equatable, Sendable {
    package struct Sample: Equatable, Sendable {
        package var color: RGBA
        package var isRemoved: Bool
    }

    /// A long drag keeps this many colors, so a change of settings stays quick on a large image.
    package static let limit = 32

    package private(set) var samples: [Sample] = []

    package init() {}
    package init(_ color: RGBA) { add(color) }

    package var added: [RGBA] { samples.filter { !$0.isRemoved }.map(\.color) }
    package var removed: [RGBA] { samples.filter(\.isRemoved).map(\.color) }

    package mutating func add(_ color: RGBA) { insert(Sample(color: color, isRemoved: false)) }
    package mutating func remove(_ color: RGBA) { insert(Sample(color: color, isRemoved: true)) }

    /// The latest word on a color counts. Past the limit the color goes whose two nearest of its kind are closest, so a
    /// long drag thins out evenly. The newest always stays.
    private mutating func insert(_ sample: Sample) {
        samples.removeAll { $0.color == sample.color }
        samples.append(sample)
        guard samples.count > Self.limit, let spare = samples.indices.dropLast().min(by: { room($0) < room($1) }) else { return }
        samples.remove(at: spare)
    }

    /// The distances from a color to the two nearest of its kind, added up.
    private func room(_ index: Int) -> Float {
        var nearest = Float.infinity, next = Float.infinity
        for (i, other) in samples.enumerated() where i != index && other.isRemoved == samples[index].isRemoved {
            let distance = simd_reduce_max(abs(other.color.simd - samples[index].color.simd))
            if distance < nearest { (nearest, next) = (distance, nearest) } else { next = min(next, distance) }
        }
        return nearest + next
    }
}

/// The image Color Range compares with its samples, read once and kept while the settings change. It holds the same
/// codes the result is made from: 16-bit words for an exact 16-bit composite and bytes for every other depth.
package struct ColorRangeImage: Sendable {
    private let colors: SelectionColors

    package init(_ image: PixelBuffer) { colors = SelectionColors(image) }
    package init(raster: RasterContent, canvas: IntSize) { colors = SelectionColors(raster: raster, canvas: canvas) }

    package var size: IntSize { colors.size }

    /// The color around `pixel`, averaged by coverage over a square of `sampleSize` pixels, with the pixel's own
    /// opacity. Nil outside the image and where the pixel is transparent.
    package func color(at pixel: IntPoint, sampleSize: Int = 1) -> RGBA? {
        let bounds = IntRect(size: size)
        guard bounds.contains(pixel) else { return nil }
        let opacity = colors[pixel.y * size.width + pixel.x].w
        guard opacity > 0 else { return nil }
        let half = clamp(sampleSize, 1, 101) / 2
        let area = IntRect(x: pixel.x - half, y: pixel.y - half, width: half * 2 + 1, height: half * 2 + 1).intersection(bounds)
        var sum = SIMD4<Double>.zero
        for y in area.minY..<area.maxY {
            for x in area.minX..<area.maxX {
                let code = SIMD4<Double>(colors[y * size.width + x])
                sum += SIMD4(code.x * code.w, code.y * code.w, code.z * code.w, code.w)
            }
        }
        let mean = sum / (sum.w * Double(colors.maximum))
        return RGBA(r: Float(mean.x), g: Float(mean.y), b: Float(mean.z), a: Float(opacity) / Float(colors.maximum))
    }

    /// A pixel matches a color fully at that color and not at all just past `fuzziness` (0…200), by its largest channel
    /// difference. With `a` its best match among the added colors and `r` its best among the removed ones, its coverage
    /// is `a(1 − r) / (1 − ar)`: added colors stay fully selected, removed ones are left out, and a color between them
    /// fades toward the nearer one. `inverted` then swaps what is selected with what isn't.
    package func selection(_ samples: ColorRangeSamples, fuzziness: Double, inverted: Bool = false) -> Selection {
        let matcher = ColorRangeMatcher(samples, in: colors, limit: colors.tolerance(fuzziness * 255 / 200))
        return Selection(mask: matcher.withKernel { kernel in
            inverted ? colors.map { 255 - kernel.coverage($0) } : colors.map { kernel.coverage($0) }
        })
    }
}

/// The samples as codes of one image, in groups that a pixel is compared with at once.
private struct ColorRangeMatcher {
    /// Eight samples, one lane each.
    struct Group {
        var x = SIMD8<UInt16>(), y = SIMD8<UInt16>(), z = SIMD8<UInt16>(), w = SIMD8<UInt16>()
        /// All ones in the lanes that don't hold an added or a removed color, which makes those as far as can be.
        var notAdded = SIMD8<UInt16>(repeating: .max), notRemoved = SIMD8<UInt16>(repeating: .max)
    }

    private var groups: [Group] = []
    private var hasAdded = false
    private var hasRemoved = false
    private let limit: Int

    init(_ samples: ColorRangeSamples, in colors: SelectionColors, limit: Int) {
        self.limit = limit
        // Colors this close give coverage within four of 255 of each other. The later one stands for both.
        let alike = limit / 64
        var kept: [(code: SIMD4<UInt16>, isRemoved: Bool)] = []
        for sample in samples.samples.reversed() {
            let code = colors.target(sample.color)
            let isCovered = kept.contains {
                let distance = SelectionColors.distance($0.code, code)
                return distance == 0 || ($0.isRemoved == sample.isRemoved && distance <= alike)
            }
            if !isCovered { kept.append((code, sample.isRemoved)) }
        }
        for (i, target) in kept.enumerated() {
            let lane = i % 8
            if lane == 0 { groups.append(Group()) }
            var group = groups.removeLast()
            group.x[lane] = target.code.x
            group.y[lane] = target.code.y
            group.z[lane] = target.code.z
            group.w[lane] = target.code.w
            if target.isRemoved { group.notRemoved[lane] = 0 } else { group.notAdded[lane] = 0 }
            groups.append(group)
        }
        hasAdded = kept.contains { !$0.isRemoved }
        hasRemoved = kept.contains(where: \.isRemoved)
    }

    func withKernel<Result>(_ body: (Kernel) -> Result) -> Result {
        groups.withUnsafeBufferPointer {
            body(Kernel(groups: $0, hasAdded: hasAdded, hasRemoved: hasRemoved, limit: limit))
        }
    }

    /// Reads the groups on several threads at once. Nothing writes them.
    struct Kernel: @unchecked Sendable {
        let groups: UnsafeBufferPointer<Group>
        let hasAdded: Bool
        let hasRemoved: Bool
        let limit: Int

        @inline(__always)
        func coverage(_ pixel: SIMD4<UInt16>) -> UInt8 {
            guard hasAdded else { return 0 }
            var nearestAdded = SIMD8<UInt16>(repeating: .max), nearestRemoved = nearestAdded
            for group in groups {
                let distances = simd_max(simd_max(Self.difference(group.x, pixel.x), Self.difference(group.y, pixel.y)),
                                         simd_max(Self.difference(group.z, pixel.z), Self.difference(group.w, pixel.w)))
                nearestAdded = simd_min(nearestAdded, distances | group.notAdded)
                nearestRemoved = simd_min(nearestRemoved, distances | group.notRemoved)
            }
            let added = match(simd_reduce_min(nearestAdded))
            guard hasRemoved, added > 0 else { return coverageByte(added) }
            let removed = match(simd_reduce_min(nearestRemoved))
            return removed >= 1 ? 0 : coverageByte(added * (1 - removed) / (1 - added * removed))
        }

        @inline(__always)
        private static func difference(_ lanes: SIMD8<UInt16>, _ value: UInt16) -> SIMD8<UInt16> {
            let value = SIMD8<UInt16>(repeating: value)
            return simd_max(lanes, value) &- simd_min(lanes, value)
        }

        /// 1 at the color, 0 past the limit.
        @inline(__always)
        private func match(_ distance: UInt16) -> Float {
            Int(distance) > limit ? 0 : 1 - Float(distance) / Float(limit + 1)
        }
    }
}
