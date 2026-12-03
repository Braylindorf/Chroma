import ChromaCore
@testable import ChromaTools
import Testing

struct ContentAwareEngineTests {
    private let rect = IntRect(x: 0, y: 0, width: 84, height: 64)
    private let holeRect = IntRect(x: 29, y: 22, width: 21, height: 19)

    private func texture(x: Int, y: Int) -> SIMD4<Float> {
        // Sawtooth stripes with a second axis, including values that do not round-trip through Float16.
        let v = 0.12 + Float(x % 7) * 0.105 + Float(y % 5) * 0.025
        return SIMD4(v, v * 0.8, v * 0.55, 1)
    }

    private func fixture() -> (ContentAwarePixels, ContentAwareMask) {
        let values = (0..<rect.area).map { i in
            holeRect.contains(IntPoint(x: i % rect.width, y: i / rect.width))
                ? SIMD4<Float>(1, 0, 0, 1) : texture(x: i % rect.width, y: i / rect.width)
        }
        return (ContentAwarePixels(rect: rect, values: values),
                ContentAwareMask(rect: holeRect, coverage: GrayBuffer(size: holeRect.size, value: 255)))
    }

    @Test func metalAndCPUContinueTextureWithoutBoundaryStep() throws {
        let (image, hole) = fixture()
        let cpu = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                     donorSelection: nil, backend: .cpu, cancellation: RetouchCancellation())
        let gpu = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                     donorSelection: nil, backend: .metal, cancellation: RetouchCancellation())
        let repeatGPU = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                           donorSelection: nil, backend: .metal, cancellation: RetouchCancellation())
        #expect(gpu.values == repeatGPU.values)
        let differences = zip(cpu.values, gpu.values).map { abs($0.x - $1.x) }
        #expect(differences.reduce(0, +) / Float(holeRect.area) < 0.015)
        var sceneError: Float = 0
        var seamError: Float = 0
        for y in holeRect.minY..<holeRect.maxY {
            for x in holeRect.minX..<holeRect.maxX {
                let expected = texture(x: x, y: y).x
                sceneError += abs(gpu[x, y].x - expected)
            }
            let outside = texture(x: holeRect.minX - 1, y: y).x
            let expectedGradient = texture(x: holeRect.minX, y: y).x - outside
            let actualGradient = gpu[holeRect.minX, y].x - outside
            seamError += abs(actualGradient - expectedGradient)
        }
        #expect(sceneError / Float(holeRect.area) < 0.065)
        #expect(seamError / Float(holeRect.height) < 0.05)
        #expect(gpu.values.allSatisfy { $0.w == 1 })
    }

    @Test func rejectsTransparentOrUnselectedDonorsAndHonorsCancellation() {
        let (image, hole) = fixture()
        var nearClear = ContentAwarePixels(rect: rect, values: Array(repeating: .zero, count: rect.area))
        nearClear.values[0] = SIMD4(1, 0, 0, 1)
        #expect(throws: ContentAwareError.noDonor) {
            try PatchMatch.fill(target: image, donor: nearClear, hole: hole, exclude: hole,
                                donorSelection: nil, backend: .cpu, cancellation: RetouchCancellation())
        }
        #expect(throws: ContentAwareError.noDonor) {
            try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                donorSelection: GrayBuffer(size: rect.size), cancellation: RetouchCancellation())
        }
        let cancellation = RetouchCancellation()
        cancellation.cancel()
        #expect(throws: CancellationError.self) {
            try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                donorSelection: nil, cancellation: cancellation)
        }
    }
}
