import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// One fresh release process per side length isolates the peak footprint:
/// scripts/bench-lock.sh env CHROMA_CONTENT_AWARE_TIMING=100 swift test -c release -Xswiftc -enable-testing --filter ContentAwareTimingTests
@MainActor
struct ContentAwareTimingTests {
    nonisolated private static let side = ProcessInfo.processInfo.environment["CHROMA_CONTENT_AWARE_TIMING"].flatMap(Int.init)

    @Test(.enabled(if: side != nil))
    func fillTimeAndPeakFootprint() throws {
        let side = try #require(Self.side)
        try #require([100, 400, 1000].contains(side))
        let canvas = IntSize(width: 6000, height: 4000)
        let hole = IntRect(x: 2400, y: 1600, width: side, height: side)
        var doc = Document(size: canvas, pixelFormat: .rgba8, background: nil)
        var layer = Layer.pixels("Texture", format: .rgba8)
        layer.withPixels { raster in
            raster.surface.fill(premultiplied: SIMD4(0.33, 0.47, 0.67, 1), in: doc.bounds)
            for y in stride(from: 0, to: canvas.height, by: 27) {
                raster.surface.fill(premultiplied: SIMD4(0.51, 0.63, 0.71, 1),
                                    in: IntRect(x: 0, y: y, width: canvas.width, height: 8).intersection(doc.bounds))
            }
            raster.surface.fill(premultiplied: SIMD4(0.9, 0.1, 0.1, 1), in: hole)
        }
        doc.insert(layer, above: nil)
        doc.setActiveLayer(layer.id)
        // Warm the synthesis pipelines without warming the measured donor region.
        var warm = doc
        warm.selection = Selection(rect: IntRect(x: 1024, y: 1024, width: 51, height: 50), canvas: canvas)
        let session = EditorSession(document: warm, name: "Warm", app: AppModel())
        session.fillSelectionContentAware()
        session.endPendingToolEdits()
        doc.selection = Selection(rect: hole, canvas: canvas)
        let measured = EditorSession(document: doc, name: "Measured", app: AppModel())
        let initial = Bench.footprintMB()
        let milliseconds = Bench.time {
            measured.fillSelectionContentAware()
            measured.endPendingToolEdits()
        }
        Bench.report("content_aware_fill_\(side)_ms", milliseconds)
        Bench.report("content_aware_fill_\(side)_before_mb", initial)
        Bench.report("content_aware_fill_\(side)_peak_mb", Bench.peakFootprintMB())
        #expect(measured.history.current.name == "Content-Aware Fill")
    }
}
