import ChromaCore
import ChromaTools
import Foundation
import Testing

@MainActor
@Suite(.serialized) struct BrushStorageBenchmarks {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["CHROMA_BENCH_BRUSH"] == "1"

    @Test(.enabled(if: enabled), arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func softBrushAndHistory(_ format: PixelFormat) throws {
        let size = IntSize(width: 4000, height: 3000)
        let doc = Document(size: size, pixelFormat: format)
        let ctx = MockToolContext(doc)
        ctx.mirrorsRenderer = true
        ctx.foregroundColor = paintBlue
        ctx.options.paint.brush = BrushSettings(diameter: 300, hardness: 0, spacing: 0.1)
        ctx.options.paint.brush.flow = 0.2
        ctx.options.paint.brush.smoothing = 0
        let brush = try #require(PaintTools.make(.brush))
        var history = History(initial: doc)
        var rates: [Double] = []
        let dabs = 101
        for row in 0..<10 {
            let y = 155.5 + Double(row * 294)
            let start = ContinuousClock.now
            brush.mouseDown(paintEvent(300.5, y, tablet: true), ctx)
            for i in 1..<dabs {
                brush.mouseDragged(paintEvent(300.5 + Double(i * 30), y, tablet: true), ctx)
            }
            brush.mouseUp(paintEvent(3300.5, y, tablet: true), ctx)
            let time = start.duration(to: .now).components
            let elapsed = Double(time.seconds) + Double(time.attoseconds) / 1e18
            rates.append(Double(dabs) / elapsed)
            history.record("Brush Tool", ctx.document)
        }

        var seen = Set(doc.allLayers.flatMap { $0.raster?.surface.tiles.values.map { ObjectIdentifier($0.storage) } ?? [] })
        var bytes = 0
        for entry in history.entries.dropFirst() {
            for layer in entry.document.allLayers {
                guard let raster = layer.raster else { continue }
                for tile in raster.surface.tiles.values where seen.insert(ObjectIdentifier(tile.storage)).inserted {
                    bytes += tile.storage.byteCount
                }
            }
        }
        let rate = rates.sorted()[rates.count / 2]
        print("BENCH \(format.rawValue)_300_px_dabs_per_s=\(String(format: "%.1f", rate))")
        print("BENCH \(format.rawValue)_history_10_strokes_tile_mb=\(Double(bytes) / 1_048_576)")
        #expect(history.entries.count == 11)
        #expect(ctx.actions.count == 10)
    }
}
