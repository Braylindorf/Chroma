import ChromaCore
import Foundation
import Testing
@testable import ChromaRender

@Suite(.serialized) struct LargeDistortionBenchmark {
    @Test func largeDistortionSample() throws {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["CHROMA_DISTORTION"], let width = Int(env["CHROMA_DISTORTION_WIDTH"] ?? ""),
              [16_384, 17_000, 30_000].contains(width) else { return }
        let sparse = width == 30_000
        let size = IntSize(width: width, height: sparse ? width : 6_000)
        let filter: Filter
        switch name {
        case "twirl": filter = .twirl(angle: 180)
        case "pinch": filter = .pinch(amount: 70)
        case "spherize": filter = .spherize(amount: 65)
        case "radial": filter = .radialBlur(amount: 10, zoom: false, center: CGPoint(x: 0.45, y: 0.55))
        default: return
        }
        var raster = RasterContent(format: .rgba8)
        let step = Tile.size
        for y in stride(from: 0, to: size.height, by: step) {
            for x in stride(from: 0, to: size.width, by: step) {
                if sparse && (x % (step * 12) != 0 || y % (step * 12) != 0) { continue }
                let color: Float = (x / step + y / step).isMultiple(of: 2) ? 0.25 : 0.75
                let block = PixelBuffer(width: min(step, size.width - x), height: min(step, size.height - y),
                                        fill: RGBA(r: color, g: color, b: color))
                raster.write(block, atDocument: IntPoint(x: x, y: y))
            }
        }
        let initial = raster.surface.storageRevision
        let engine = FilterEngine()
        _ = try engine.apply(filter, to: PixelBuffer(size: IntSize(width: 16, height: 16)))
        let start = ProcessInfo.processInfo.systemUptime
        try engine.apply(filter, to: &raster, canvas: size, selection: nil)
        print("DISTORTION_SAMPLE \(name) \(width) \(ProcessInfo.processInfo.systemUptime - start)")
        #expect(raster.surface.storageRevision != initial)
    }
}
