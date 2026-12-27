import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import CoreGraphics
import Foundation
import Testing

/// Opens a saved document in a fresh process and shows its first canvas frame: what the user waits
/// for after double-clicking a file, and the memory the open document costs with nothing else loaded.
/// Opt-in; `scripts/bench.sh` runs it on the files `ResourceBenchmarks` saved:
///
///     CHROMA_BENCH_OPEN=/path/p.chroma CHROMA_BENCH_OPEN_LABEL=chroma \
///       swift test -c release -Xswiftc -enable-testing --filter BenchFreshOpen
///
/// Keys: `fresh_open_<label>_read_ms` (file → Document), `_first_frame_ms` (first canvas frame at fit
/// on a new compositor), `_to_first_frame_ms` (both), `_pixels_mb` (CPU tile + mask memory of the
/// document), `_footprint_mb` (process growth after the first frame, excluding Metal setup) and
/// `_overhead_mb` (footprint beyond the document's pixels: caches, GPU textures, allocator slack).
@MainActor
@Suite(.serialized) struct BenchFreshOpen {
    nonisolated static let path = ProcessInfo.processInfo.environment["CHROMA_BENCH_OPEN"]

    @Test(.enabled(if: path != nil)) func open() throws {
        let env = ProcessInfo.processInfo.environment
        let url = URL(fileURLWithPath: Self.path ?? "")
        let key = "fresh_open_" + (env["CHROMA_BENCH_OPEN_LABEL"] ?? url.pathExtension)
        let format = PixelFormat(rawValue: env["CHROMA_BENCH_FORMAT"] ?? "") ?? .rgba8
        Bench.report("\(key)_metal_warmup_ms", try Bench.warmUpMetal(format: format))
        let viewSize = CGSize(width: 1512, height: 900)

        let base = Bench.footprintMB()
        var reads: [Double] = [], frames: [Double] = []
        for i in 0..<Bench.repeats {
            var doc = Document(size: IntSize(width: 1, height: 1))
            reads.append(try Bench.time { doc = try DocumentIO.read(from: url) })
            let compositor = Compositor()
            frames.append(try Bench.time {
                try compositor.renderViewportFrame(doc, viewport: Viewport.fit(doc.size, in: viewSize),
                                                   viewSize: viewSize, dirty: nil)
            })
            if i == 0 {
                // Memory is only meaningful for the first open: later ones reuse freed allocations.
                let pixels = Bench.pixelMB([doc])
                let footprint = Bench.footprintMB() - base
                Bench.report("\(key)_format", doc.pixelFormat.rawValue)
                Bench.report("\(key)_pixels_mb", pixels)
                Bench.report("\(key)_footprint_mb", footprint)
                Bench.report("\(key)_overhead_mb", footprint - pixels)
            }
            if (reads.reduce(0, +) + frames.reduce(0, +)) / 1000 > Bench.repeatTimeLimit { break }
        }
        Bench.report("\(key)_read_ms", Bench.percentile(reads, 0.5))
        Bench.report("\(key)_first_frame_ms", Bench.percentile(frames, 0.5))
        Bench.report("\(key)_to_first_frame_ms", Bench.percentile(zip(reads, frames).map(+), 0.5))
    }
}
