import ChromaCore
import simd

/// Deterministic exemplar synthesis. Field coordinates are relative to their own target and donor
/// grids, so an explicit source can be across the canvas without enlarging the scratch windows.
enum PatchMatch {
    enum Backend { case automatic, cpu, metal }

    struct Grid {
        let rect: IntRect
        let width: Int
        let height: Int
        var pixels: [SIMD4<Float>]
        /// Target: 1 means a hole. Donor: 1 means the full cell is usable.
        let flags: [UInt32]

        init(pixels image: ContentAwarePixels, rect: IntRect, step: Int,
             flag: (Int, Int, SIMD4<Float>) -> Bool, requireAll: Bool,
             cancellation: RetouchCancellation) throws {
            self.rect = rect
            width = (rect.width + step - 1) / step
            height = (rect.height + step - 1) / step
            var colors: [SIMD4<Float>] = []
            var flags: [UInt32] = []
            colors.reserveCapacity(width * height)
            flags.reserveCapacity(width * height)
            for row in 0..<height {
                try cancellation.check()
                for col in 0..<width {
                    let left = rect.x + col * step, top = rect.y + row * step
                    var sum = SIMD4<Float>.zero
                    var count: Float = 0
                    var marked = 0
                    let right = min(left + step, rect.maxX), bottom = min(top + step, rect.maxY)
                    for y in top..<bottom {
                        for x in left..<right {
                            let pixel = image[x, y]
                            let valid = flag(x, y, pixel)
                            if valid { marked += 1 }
                            if valid == requireAll, pixel.w > 0.001 {
                                sum += pixel
                                count += 1
                            }
                        }
                    }
                    colors.append(sum / max(count, 1))
                    let use = requireAll ? marked == step * step : marked > 0
                    flags.append(use ? 1 : 0)
                }
            }
            pixels = colors
            self.flags = flags
        }
    }

    /// Layout shared with the Metal kernels.
    struct Parameters {
        let targetSize: SIMD2<Int32>
        let donorSize: SIMD2<Int32>
        let donorOrigin: SIMD2<Int32>
        let candidateCount: UInt32
        let iteration: UInt32
        let seed: UInt32
        let structure: Float
    }

    struct Level {
        var target: Grid
        let donor: Grid
        let usable: [UInt32]
        let candidates: [Int32]
        var preferred: SIMD2<Int32>
        let step: Int

        init(target: Grid, donor: Grid, step: Int, preferred: IntPoint, radius: Int) {
            self.target = target
            self.donor = donor
            self.step = step
            self.preferred = SIMD2(Int32(floorDiv(target.rect.x + preferred.x - donor.rect.x, step)),
                                   Int32(floorDiv(target.rect.y + preferred.y - donor.rect.y, step)))
            var usable = [UInt32](repeating: 0, count: donor.flags.count)
            var candidates: [Int32] = []
            if donor.width > radius * 2, donor.height > radius * 2 {
                for y in radius..<(donor.height - radius) {
                    for x in radius..<(donor.width - radius) {
                        let i = y * donor.width + x
                        guard donor.flags[i] != 0 else { continue }
                        var valid = true
                        for py in -radius...radius {
                            for px in -radius...radius where donor.flags[i + py * donor.width + px] == 0 {
                                valid = false
                                break
                            }
                            if !valid { break }
                        }
                        if valid {
                            usable[i] = 1
                            candidates.append(Int32(i))
                        }
                    }
                }
            }
            self.usable = usable
            self.candidates = candidates
        }

        /// Choose a coherent starting translation using the known collar around the hole.
        /// A matching translation anchors repeated patterns; later passes can replace it locally.
        mutating func align(to hole: IntRect, cancellation: RetouchCancellation) throws {
            let left = (hole.minX - target.rect.x) / step
            let top = (hole.minY - target.rect.y) / step
            let right = (hole.maxX - 1 - target.rect.x) / step
            let bottom = (hole.maxY - 1 - target.rect.y) / step
            let center = SIMD2<Int32>(Int32((left + right) / 2), Int32((top + bottom) / 2))
            var probes: [(Int, Int, SIMD4<Float>)] = []
            func add(_ x: Int, _ y: Int) {
                guard x >= 0, x < target.width, y >= 0, y < target.height else { return }
                let i = y * target.width + x
                let color = target.pixels[i]
                if target.flags[i] == 0, color.w > 0.015 { probes.append((x, y, color)) }
            }
            for x in stride(from: left, through: right, by: max(1, (right - left) / 10)) {
                add(x, top - 1)
                add(x, bottom + 1)
            }
            for y in stride(from: top, through: bottom, by: max(1, (bottom - top) / 10)) {
                add(left - 1, y)
                add(right + 1, y)
            }
            guard probes.count >= 4 else { return }
            let original = preferred
            var best = Float.greatestFiniteMagnitude
            let interval = max(1, candidates.count / 6000)
            for i in stride(from: 0, to: candidates.count, by: interval) {
                if i % (interval * 64) == 0 { try cancellation.check() }
                let c = Int(candidates[i])
                let x = c % donor.width - Int(center.x), y = c / donor.width - Int(center.y)
                let distance = abs(x - Int(original.x)) + abs(y - Int(original.y))
                var score = Float(distance) * 0.00001
                for (u, v, color) in probes {
                    let a = u + x, b = v + y
                    guard a >= 0, a < donor.width, b >= 0, b < donor.height else {
                        score += 1
                        continue
                    }
                    let index = b * donor.width + a
                    if donor.flags[index] == 0 { score += 1 }
                    else { score += simd_length_squared(color - donor.pixels[index]) }
                    if score >= best { break }
                }
                if score < best {
                    best = score
                    preferred = SIMD2(Int32(x), Int32(y))
                }
            }
            // If the patch cannot explain the context, keep the original search anchor.
            if best / Float(probes.count) > 0.025 { preferred = original }
        }

        func parameters(_ iteration: Int, seed: UInt32, structure: Float) -> Parameters {
            Parameters(targetSize: SIMD2(Int32(target.width), Int32(target.height)),
                       donorSize: SIMD2(Int32(donor.width), Int32(donor.height)),
                       donorOrigin: preferred, candidateCount: UInt32(candidates.count),
                       iteration: UInt32(iteration), seed: seed, structure: structure)
        }

        func field(from parent: (level: Level, field: [Int32])?) -> [Int32] {
            guard let (coarse, field) = parent else { return [Int32](repeating: -1, count: target.flags.count) }
            let ratio = coarse.step / step
            return target.flags.indices.map { i in
                guard target.flags[i] != 0 else { return -1 }
                let x = i % target.width, y = i / target.width
                let p = field[(y / ratio) * coarse.target.width + x / ratio]
                guard p >= 0 else { return -1 }
                let dx = Int(p) % coarse.donor.width * ratio + x % ratio
                let dy = Int(p) / coarse.donor.width * ratio + y % ratio
                guard dx < donor.width, dy < donor.height else { return -1 }
                let index = dy * donor.width + dx
                return usable[index] != 0 ? Int32(index) : -1
            }
        }
    }

    static func fill(target: ContentAwarePixels, donor: ContentAwarePixels, hole: ContentAwareMask,
                     exclude: ContentAwareMask?, donorSelection: GrayBuffer?, preferred: IntPoint = .zero,
                     structure: Double = 4, seed: UInt32 = 0xC010_AE37, backend: Backend = .automatic,
                     cancellation: RetouchCancellation) throws -> ContentAwarePixels {
        var finest = 1
        while max(target.rect.width, target.rect.height) / finest > 224 ||
                max(donor.rect.width, donor.rect.height) / finest > 640 { finest *= 2 }
        let scales = [finest * 4, finest * 2, finest].filter {
            min(target.rect.width, target.rect.height, donor.rect.width, donor.rect.height) >= $0 * 5
        }
        var parent: (level: Level, field: [Int32])?
        for step in scales.isEmpty ? [finest] : scales {
            try cancellation.check()
            let targetGrid = try Grid(pixels: target, rect: target.rect, step: step,
                                  flag: { x, y, _ in hole[x, y] > 0 }, requireAll: false, cancellation: cancellation)
            let donorGrid = try Grid(pixels: donor, rect: donor.rect, step: step,
                                 flag: { x, y, p in
                p.w > 0.015 && (exclude?[x, y] ?? 0) == 0 && (donorSelection?[x, y] ?? 255) > 0
            }, requireAll: true, cancellation: cancellation)
            var level = Level(target: targetGrid, donor: donorGrid, step: step, preferred: preferred, radius: 1)
            guard !level.candidates.isEmpty else { continue }
            try level.align(to: hole.rect, cancellation: cancellation)
            let initial = level.field(from: parent)
            let weight = Float(clamp(structure.isFinite ? structure : 4, 1, 7))
            let useMetal = backend == .metal || (backend == .automatic && targetGrid.flags.count >= 2048)
            let gpu = useMetal ? try PatchMatchMetal.run(level, field: initial, seed: seed, structure: weight,
                                                        cancellation: cancellation) : nil
            if backend == .metal, gpu == nil { throw ContentAwareError.samplingFailed }
            let field = try gpu ?? PatchMatchReference.run(level, field: initial, seed: seed, structure: weight,
                                                          cancellation: cancellation)
            parent = (level, field)
        }
        guard let (level, field) = parent else { throw ContentAwareError.noDonor }
        return try reconstruct(level, field: field, donor: donor, hole: hole, cancellation: cancellation)
    }

    private static func reconstruct(_ level: Level, field: [Int32], donor: ContentAwarePixels,
                                    hole: ContentAwareMask, cancellation: RetouchCancellation) throws -> ContentAwarePixels {
        let step = level.step, target = level.target
        var result = [SIMD4<Float>](repeating: .zero, count: hole.rect.area)
        try result.withUnsafeMutableBufferPointer { output in
            for y in hole.rect.minY..<hole.rect.maxY {
                try cancellation.check()
                let ty = (y - target.rect.y) / step
                for x in hole.rect.minX..<hole.rect.maxX where hole[x, y] != 0 {
                    let tx = (x - target.rect.x) / step
                    let center = Int(field[ty * target.width + tx])
                    guard center >= 0 else { continue }
                    let u = donor.rect.x + (center % level.donor.width) * step + (x - target.rect.x) % step
                    let v = donor.rect.y + (center / level.donor.width) * step + (y - target.rect.y) % step
                    // The voted, coarse image guides matching. Reconstruct from the winning native
                    // donor texel so high-frequency detail and Float32 precision survive the pyramid.
                    output[(y - hole.rect.y) * hole.rect.width + x - hole.rect.x] = donor[u, v]
                }
            }
        }
        return ContentAwarePixels(rect: hole.rect, values: result)
    }
}

extension RetouchCancellation {
    @inline(__always) func check() throws {
        if isCancelled { throw CancellationError() }
    }
}
