import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct FreeTransformDragBenchmark {
    @Test func sizedTransformDrag() throws {
        guard let count = ProcessInfo.processInfo.environment["CHROMA_TRANSFORM_DRAG_LAYERS"].flatMap(Int.init),
              count == 1 || count == 20 else { return }
        let size = IntSize(width: 4000, height: 3000)
        var raster = RasterContent(format: .rgba8)
        raster.surface.fill(premultiplied: SIMD4(0.2, 0.3, 0.4, 0.75), in: IntRect(size: size))
        let layers = (0..<count).map { index in
            var placed = raster
            placed.offset = IntPoint(x: index, y: index)
            return Layer(name: "Layer \(index + 1)", content: .pixels(placed))
        }
        var document = Document(size: size, layers: layers)
        document.selectedLayerIDs = Set(layers.map(\.id))
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("transform-drag")), files: [])
        let session = EditorSession(document: document, name: "Free Transform Drag", app: app)
        let view = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(size, in: view)
        session.viewport = fit
        let canvas = Compositor()
        try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: view, dirty: nil)

        SelectionTools.beginFreeTransform(session)
        let tool = session.activeTool
        let center = CGPoint(x: 2000, y: 1500)
        tool.mouseDown(ToolEvent(location: center, modifiers: .control), session)
        defer { tool.cancelPending(session) }

        var events: [Double] = []
        var frames: [Double] = []
        for i in 1...32 {
            let point = center + CGPoint(x: Double(i) * 2.25, y: Double(i) * 0.75)
            let event = ToolEvent(location: point, modifiers: .control, timestamp: Double(i) / 120)
            events.append(Bench.time { tool.mouseDragged(event, session) })
            if i.isMultiple(of: 2) {
                let elapsed = try Bench.time {
                    try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: view,
                                                   dirty: .zero, transform: session.transformPreview)
                }
                if i > 2 { frames.append(elapsed) }
            }
        }
        #expect(session.transformPreview != nil)
        Bench.reportFrames("sized_transform_\(count)_event_main", Array(events.dropFirst(2)), max: true)
        Bench.reportFrames("sized_transform_\(count)_frame", frames)
    }
}
