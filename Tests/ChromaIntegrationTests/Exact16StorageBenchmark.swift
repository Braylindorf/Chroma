import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import Foundation
import Testing

/// Uses the same generated 31-layer input for both representations. Dirty rectangles exercise
/// display independently of brush edits.
@MainActor @Suite(.serialized) struct Exact16StorageBenchmark {
    nonisolated private static let variant = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16"]

    @Test(.enabled(if: variant != nil))
    func displayAndNativeFiles() throws {
        try #require(ResourceBenchmarks.format == .rgba16f, "Use CHROMA_BENCH_FORMAT=rgba16f for the matched source")
        let baseline = Bench.footprintMB()
        _ = try Bench.warmUpMetal(format: .rgba16f)
        var document = ResourceBenchmarks.makeProject("complex")
        if Self.variant == "exact" { document.convertPixelFormat(to: .rgba16u) }
        #expect(document.allLayers.count == 31)
        Bench.report("exact_storage_format", document.pixelFormat.rawValue)
        Bench.report("exact_document_mb", Bench.pixelMB([document]))

        let view = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(document.size, in: view)
        var full = fit
        full.zoom = 1
        for (label, viewport) in [("fit", fit), ("100pct", full)] {
            let compositor = Compositor()
            let first = try Bench.time {
                try compositor.renderViewportFrame(document, viewport: viewport, viewSize: view, dirty: nil)
            }
            Bench.report("exact_first_\(label)_ms", first)
            var frames: [Double] = []
            for i in 0..<40 {
                let dirty = IntRect(x: 2700 + i * 16, y: 1830 + i % 7 * 40, width: 224, height: 200)
                frames.append(try Bench.time {
                    try compositor.renderViewportFrame(document, viewport: viewport, viewSize: view, dirty: dirty)
                })
            }
            Bench.reportFrames("exact_dirty_\(label)", frames)
        }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("chroma-exact16-\(UUID())")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let native = directory.appendingPathComponent("complex.chroma")
        try Bench.fileOperation("exact_save") { try DocumentIO.writeNative(document, to: native) }
        Bench.report("exact_file_mb", Bench.fileMB(native))
        var reopened: Document?
        try Bench.fileOperation("exact_open") {
            reopened = nil
            reopened = try DocumentIO.read(from: native)
        }
        let actual = try #require(reopened)
        #expect(actual.pixelFormat == .rgba16u)
        for layer in document.allLayers {
            guard let source = layer.raster else { continue }
            let target = try #require(actual.layer(layer.id)?.raster)
            #expect(target.surface.format == .rgba16u && source.offset == target.offset)
            #expect(source.surface.tiles.keys == target.surface.tiles.keys)
            for (key, tile) in source.surface.tiles {
                let result = try #require(target.surface.tiles[key])
                let expected = tile.converted(to: .rgba16u)
                #expect(expected.withUnsafeBytes { a in result.withUnsafeBytes { b in a.elementsEqual(b) } })
            }
        }
        Bench.report("exact_peak_process_mb", Bench.peakFootprintMB() - baseline)
    }
}
