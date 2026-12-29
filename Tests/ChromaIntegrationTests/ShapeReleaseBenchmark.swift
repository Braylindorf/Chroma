import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Main-thread time of the event that releases an anchor of a curved shape covering most of a 6000 × 4000 canvas.
/// Opt in with `CHROMA_BENCH_SHAPE_RELEASE=1`, in release, under `scripts/bench-lock.sh`.
@MainActor @Suite(.serialized) struct ShapeReleaseBenchmark {
    private static let corner = CGPoint(x: 5700, y: 3700)

    private func fixture(_ format: PixelFormat) throws -> PenShapeFixture {
        let curve = Subpath(anchors: [
            PathAnchor(CGPoint(x: 300, y: 300), in: CGPoint(x: 100, y: 1200), out: CGPoint(x: 1800, y: 60)),
            PathAnchor(CGPoint(x: 5700, y: 300), in: CGPoint(x: 4200, y: 60), out: CGPoint(x: 5900, y: 1400)),
            PathAnchor(Self.corner),
            PathAnchor(CGPoint(x: 300, y: 3700), in: CGPoint(x: 1800, y: 3940), out: CGPoint(x: 100, y: 2600))
        ], isClosed: true)
        var document = ChromaCore.Document(size: IntSize(width: 6000, height: 4000), pixelFormat: format, background: .clear)
        let shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: [curve]))), rect: .zero, fill: RGBA(r: 0, g: 0, b: 1))
        let drawn = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: format)
        let layer = Layer(name: "Curve", content: .shape(shape, rendered: drawn))
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        let fixture = try PenShapeFixture(document)
        fixture.session.viewport = Viewport(zoom: 0.1, center: CGPoint(x: 3000, y: 2000))
        fixture.session.setActiveTool(.directSelection)
        return fixture
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_SHAPE_RELEASE"] == "1"),
          arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func curvedShapeRelease(_ format: PixelFormat) async throws {
        let f = try fixture(format), s = f.session, clock = ContinuousClock()
        func milliseconds(_ d: Duration) -> Double { Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15 }
        for caughtUp in [false, true] {
            var release: [Double] = [], landed: [Double] = []
            for _ in 0..<12 {
                f.down(Self.corner.x, Self.corner.y)
                for i in 1...10 { f.drag(Self.corner.x - Double(i) * 12, Self.corner.y - Double(i) * 7) }
                let end = CGPoint(x: Self.corner.x - 120, y: Self.corner.y - 70)
                if caughtUp { try #require(await eventually(within: 60) { f.outline?.first?.anchors[2].point == end }) }
                let start = clock.now
                f.up(end.x, end.y)
                release.append(milliseconds(clock.now - start))
                try #require(await eventually(within: 60) { f.step == 1 })
                landed.append(milliseconds(clock.now - start))
                #expect(f.outline?.first?.anchors[2].point == end)
                s.undo()
            }
            func line(_ v: [Double]) -> String {
                let v = v.sorted()
                return String(format: "min %.3f median %.3f max %.3f", v[0], (v[5] + v[6]) / 2, v[11])
            }
            print("SHAPE RELEASE \(format) \(caughtUp ? "after" : "before") the preview: mouse-up \(line(release)) ms, committed \(line(landed)) ms")
        }
    }
}
