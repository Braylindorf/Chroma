import ChromaCore
import Dispatch
import Foundation
import Testing

@Suite(.serialized)
struct PixelConversionBenchmarks {
    static let enabled = ProcessInfo.processInfo.environment["CHROMA_BENCH_CONVERSIONS"] == "1"

    @Test(.enabled(if: enabled)) func throughput() {
        let width = 4096, height = 2048, count = width * height
        let rgba8 = (0..<count).map { i in UInt32(truncatingIfNeeded: i &* 0x9E3779B9) | 0x01000000 }
        var rgba16f = [Float16](repeating: 0, count: count * 4)
        var output = [UInt32](repeating: 0, count: count)

        for workers in [1, 8] {
            rgba8.withUnsafeBytes { input in
                rgba16f.withUnsafeMutableBufferPointer { result in
                    nonisolated(unsafe) let src = input.baseAddress!
                    nonisolated(unsafe) let dst = result.baseAddress!
                    measure("decode_\(workers)_mb_s", count: count) {
                        DispatchQueue.concurrentPerform(iterations: workers) { worker in
                            let n = count / workers, start = worker * n * 4
                            PixelConversion.toFloat16(src + start, format: .rgba8, dst + start, count: n)
                        }
                    }
                }
            }
            rgba16f.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBytes { result in
                    nonisolated(unsafe) let src = input.baseAddress!
                    nonisolated(unsafe) let dst = result.baseAddress!
                    measure("encode_\(workers)_mb_s", count: count) {
                        DispatchQueue.concurrentPerform(iterations: workers) { worker in
                            let n = count / workers, start = worker * n * 4
                            PixelConversion.fromFloat16(src + start, dst + start, format: .rgba8, count: n)
                        }
                    }
                }
            }
        }
        #expect(output == rgba8)

        let working = PixelBuffer(width: width, height: height, data: rgba16f)
        let tiled = TiledSurface(buffer: working, format: .rgba8)
        measure("tiled_read_mb_s", count: count) {
            let read = tiled.read(working.bounds)
            precondition(read.pixel(27, 42) == working.pixel(27, 42))
        }
        var destination = tiled
        measure("tiled_write_mb_s", count: count) {
            destination.write(working, at: .zero)
        }
        #expect(destination.pixel(at: IntPoint(x: 27, y: 42)) == tiled.pixel(at: IntPoint(x: 27, y: 42)))
    }

    private func measure(_ key: String, count: Int, _ body: () -> Void) {
        body()
        var durations: [Double] = []
        for _ in 0..<7 {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            durations.append(Double(DispatchTime.now().uptimeNanoseconds - start))
        }
        // Count both the four input/output bytes and the eight working bytes per pixel.
        let mbPerSecond = Double(count * 12) * 1000 / durations.sorted()[durations.count / 2]
        print("BENCH \(key)=\(String(format: "%.1f", mbPerSecond))")
    }
}
