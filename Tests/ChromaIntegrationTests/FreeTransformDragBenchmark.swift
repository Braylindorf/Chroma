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
        let bends = ProcessInfo.processInfo.environment["CHROMA_TRANSFORM_DRAG_WARP"] == "1"
        let size = bends ? IntSize(width: 6000, height: 4000) : IntSize(width: 4000, height: 3000)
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

        SelectionTools.beginFreeTransform(session, mode: bends ? .warp : nil)
        let tool = session.activeTool
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        tool.mouseDown(ToolEvent(location: center, modifiers: .control), session)
        defer { tool.cancelPending(session) }

        // A bend that is already strong, so the grid is as fine as it gets.
        if bends { tool.mouseDragged(ToolEvent(location: center + CGPoint(x: 700, y: -900), modifiers: .control), session) }
        let reach = bends ? CGPoint(x: 700, y: -900) : .zero, name = bends ? "warp" : "sized_transform"
        var events: [Double] = []
        var frames: [Double] = []
        for i in 1...32 {
            let point = center + reach + CGPoint(x: Double(i) * 2.25, y: Double(i) * 0.75)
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
        Bench.reportFrames("\(name)_\(count)_event_main", Array(events.dropFirst(2)), max: true)
        Bench.reportFrames("\(name)_\(count)_frame", frames)
        guard bends else { return }
        let close = Viewport(zoom: 1, center: center)
        var closeFrames: [Double] = []
        for i in 1...16 {
            tool.mouseDragged(ToolEvent(location: center + reach + CGPoint(x: Double(i) * 3, y: Double(i)), modifiers: .control), session)
            let elapsed = try Bench.time {
                try canvas.renderViewportFrame(session.document, viewport: close, viewSize: view, dirty: .zero, transform: session.transformPreview)
            }
            if i > 2 { closeFrames.append(elapsed) }
        }
        Bench.reportFrames("\(name)_\(count)_frame_100", closeFrames)
        Bench.report("\(name)_\(count)_commit_ms", Bench.time { tool.commitPending(session) })
    }
}
