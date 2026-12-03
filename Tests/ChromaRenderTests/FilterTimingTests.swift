import ChromaCore
import Foundation
import Testing
@testable import ChromaRender

@Suite(.serialized) struct FilterTimingTests {
    @Test func gaussianAndUnsharpOnTwelveMegapixels() throws {
        let size = IntSize(width: 4000, height: 3000)
        var input = PixelBuffer(size: size)
        input.data.withUnsafeMutableBufferPointer { data in
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let value: Float16 = (x / 64 + y / 64).isMultiple(of: 2) ? 0.25 : 0.75
                    let i = (y * size.width + x) * 4
                    data[i] = value
                    data[i + 1] = value
                    data[i + 2] = value
                    data[i + 3] = 1
                }
            }
        }
        let engine = FilterEngine()
        let filters: [Filter] = [.gaussianBlur(radius: 50), .unsharpMask(amount: 100, radius: 50, threshold: 0)]
        for filter in filters {
            let warmup = try engine.apply(filter, to: input)
            #expect(warmup.pixel(32, 32) != input.pixel(32, 32))
            let milliseconds = try (0..<3).map { _ in
                let start = ProcessInfo.processInfo.systemUptime
                _ = try engine.apply(filter, to: input)
                return (ProcessInfo.processInfo.systemUptime - start) * 1000
            }.sorted()

            let original = RasterContent(buffer: input)
            var raster = original
            let start = ProcessInfo.processInfo.systemUptime
            try engine.apply(filter, to: &raster, canvas: size, selection: nil)
            let rasterTime = (ProcessInfo.processInfo.systemUptime - start) * 1000
            #expect(raster.pixel(atDocument: IntPoint(x: 32, y: 32)) == warmup.pixel(32, 32))
            print("BENCH \(engine.context.device.name) | \(filter.kind.displayName) r=50, 4000×3000 | buffer median \(String(format: "%.1f", milliseconds[1])) ms | raster \(String(format: "%.1f", rasterTime)) ms")
        }
    }
}
