import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaUI
import Testing

/// Opt-in display timing for a paint layer inside an ordinary group and inside an artboard.
@MainActor
@Suite(.serialized) struct ArtboardDisplayBenchmark {
    @Test(.enabled(if: ResourceBenchmarks.size == "complex"))
    func paintFramesInsideBoard() throws {
        _ = try Bench.warmUpMetal(format: .rgba8)
        var document = ResourceBenchmarks.makeProject("complex")
        let lastLayer = document.layers.popLast()
        let paint = try #require(lastLayer)
        // Preserve the other layers' ordering and paint the same layer on both variants.
        var scope = Layer.group("Paint scope", children: [paint])
        scope.blendMode = .normal
        document.layers.append(scope)
        document.setActiveLayer(paint.id)
        let rect = IntRect(x: 800, y: 600, width: 4500, height: 2800)
        let app = AppModel()
        for run in 1...3 {
            for isArtboard in [false, true] {
                document.updateLayer(scope.id) {
                    $0.artboard = isArtboard ? Artboard(rect: rect, background: .transparent) : nil
                }
                let session = EditorSession(document: document, name: "Artboard timing", app: app)
                let name = isArtboard ? "artboard" : "group"
                for (zoom, atFit) in [("fit", true), ("100pct", false)] {
                    let compositor = Compositor()
                    let context = BenchContext(baseline: 0, session: session, canvas: compositor, paintLayer: paint.id)
                    let viewport = atFit ? context.fit : context.full
                    _ = try compositor.renderViewportFramesUntilRefined(session.document, viewport: viewport,
                                                                        viewSize: context.viewSize, dirty: nil)
                    var times: [Double] = []
                    for index in 0..<40 {
                        times.append(try context.frame(viewport, dirty: context.dab(index)))
                    }
                    Bench.reportFrames("\(name)_\(zoom)_run\(run)_paint_frame", times)
                }
            }
        }
    }
}
