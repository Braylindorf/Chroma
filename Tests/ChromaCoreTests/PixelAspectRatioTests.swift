import ChromaCore
import CoreGraphics
import Testing

@Suite struct PixelAspectRatioTests {
    @Test func fitPanAndAnchoredZoomUseCorrectedPixelShape() {
        let size = IntSize(width: 120, height: 70)
        let view = CGSize(width: 480, height: 300)
        var viewport = Viewport.fit(size, in: view, padding: 0, allowUpscale: true, pixelAspect: 2)
        #expect(viewport.zoom == 2)
        #expect(viewport.documentToView(.zero, viewSize: view).x == 0)
        #expect(viewport.documentToView(CGPoint(x: size.width, y: 0), viewSize: view).x == 480)
        viewport.rotation = .pi / 4

        let point = CGPoint(x: 51, y: 23)
        let projected = viewport.documentToView(point, viewSize: view)
        check(viewport.viewToDocument(projected, viewSize: view), is: point)
        let movement = CGPoint(x: 17, y: 33)
        viewport.pan(by: movement)
        let panned = viewport.documentToView(point, viewSize: view)
        check(panned, is: CGPoint(x: projected.x + movement.x, y: projected.y + movement.y))
        viewport.zoom(to: 5, anchor: panned, viewSize: view)
        check(viewport.documentToView(point, viewSize: view), is: panned)
    }

    private func check(_ actual: CGPoint, is expected: CGPoint) {
        #expect(abs(actual.x - expected.x) < 1e-8)
        #expect(abs(actual.y - expected.y) < 1e-8)
    }
}
