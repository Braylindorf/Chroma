import ChromaCore
import simd

/// Scalar reference for the Jacobi field updates and patch voting in PatchMatchMetal.
enum PatchMatchReference {
    static let passes = 7
    private static let cross = [SIMD2<Int32>(0, 0), SIMD2(-1, 0), SIMD2(1, 0), SIMD2(0, -1), SIMD2(0, 1)]

    static func run(_ level: PatchMatch.Level, field initial: [Int32], seed: UInt32, structure: Float,
                    cancellation: RetouchCancellation) throws -> [Int32] {
        var field = initial
        var pixels = level.target.pixels
        for pass in 0..<passes {
            let p = level.parameters(pass, seed: seed, structure: structure)
            var next = field
            for y in 0..<p.targetSize.y {
                try cancellation.check()
                for x in 0..<p.targetSize.x {
                    let i = Int(y * p.targetSize.x + x)
                    guard level.target.flags[i] == 1 else { continue }
                    let xy = SIMD2(x, y)
                    var state = hash(UInt32(i) &+ p.seed &+ p.iteration &* 0x9e37_79b9)
                    var best = field[i]
                    var score = Float.greatestFiniteMagnitude
                    func consider(_ d: SIMD2<Int32>) {
                        guard inside(d, p.donorSize) else { return }
                        let j = Int(d.y * p.donorSize.x + d.x)
                        guard level.usable[j] == 1 else { return }
                        var error: Float = 0
                        for offset in cross {
                            let a = xy &+ offset
                            guard inside(a, p.targetSize) else { continue }
                            let k = Int(a.y * p.targetSize.x + a.x)
                            let known = level.target.flags[k] == 0
                            if !known && (pass == 0 || field[k] < 0) { continue }
                            let b = d &+ offset
                            let other = level.donor.pixels[Int(b.y * p.donorSize.x + b.x)]
                            let delta = pixels[k] - other
                            error += simd_length_squared(delta) * (known ? 1 : 0.035 * structure)
                        }
                        let distance = d &- xy &- p.donorOrigin
                        error += Float(abs(distance.x) + abs(distance.y)) * (0.000002 * structure)
                        if error < score { score = error; best = Int32(j) }
                    }
                    if best >= 0 { consider(point(best, p.donorSize.x)) }
                    consider(xy &+ p.donorOrigin)
                    let jump: Int32 = pass == 1 ? 4 : pass == 2 ? 2 : 1
                    for offset in cross.dropFirst() {
                        let neighbor = xy &+ offset &* SIMD2(repeating: jump)
                        guard inside(neighbor, p.targetSize) else { continue }
                        let proposal = field[Int(neighbor.y * p.targetSize.x + neighbor.x)]
                        if proposal >= 0 { consider(point(proposal, p.donorSize.x) &+ xy &- neighbor) }
                    }
                    consider(point(level.candidates[Int(random(&state) % p.candidateCount)], p.donorSize.x))
                    var radius = max(p.donorSize.x, p.donorSize.y) / 2
                    while radius > 0 {
                        let center = point(best, p.donorSize.x)
                        let u = Int32(random(&state) % UInt32(2 * radius + 1)) - radius
                        let v = Int32(random(&state) % UInt32(2 * radius + 1)) - radius
                        consider(center &+ SIMD2(u, v))
                        radius /= 2
                    }
                    next[i] = best
                }
            }
            field = next
            if pass + 1 == passes { break }
            for y in 0..<p.targetSize.y {
                try cancellation.check()
                for x in 0..<p.targetSize.x {
                    let i = Int(y * p.targetSize.x + x)
                    guard field[i] >= 0 else { continue }
                    var sum = SIMD4<Float>.zero
                    var count: Float = 0
                    for offset in cross {
                        let a = SIMD2(x, y) &+ offset
                        guard inside(a, p.targetSize) else { continue }
                        let neighbor = field[Int(a.y * p.targetSize.x + a.x)]
                        guard neighbor >= 0 else { continue }
                        let d = point(neighbor, p.donorSize.x) &- offset
                        let weight: Float = offset == .zero ? 4 : 1
                        sum += level.donor.pixels[Int(d.y * p.donorSize.x + d.x)] * weight
                        count += weight
                    }
                    pixels[i] = sum / count
                }
            }
        }
        return field
    }

    @inline(__always) private static func inside(_ xy: SIMD2<Int32>, _ size: SIMD2<Int32>) -> Bool {
        xy.x >= 0 && xy.y >= 0 && xy.x < size.x && xy.y < size.y
    }
    @inline(__always) private static func point(_ i: Int32, _ width: Int32) -> SIMD2<Int32> { SIMD2(i % width, i / width) }

    @inline(__always) private static func hash(_ input: UInt32) -> UInt32 {
        var n = input ^ (input >> 16)
        n = n &* 0x7feb_352d
        n ^= n >> 15
        n = n &* 0x846c_a68b
        return n ^ (n >> 16)
    }

    @inline(__always) private static func random(_ state: inout UInt32) -> UInt32 {
        state = state &* 1_664_525 &+ 1_013_904_223
        return state >> 8
    }
}
