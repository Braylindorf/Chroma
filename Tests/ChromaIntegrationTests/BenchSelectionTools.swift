import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// Main-thread cost per input event for the selection, crop, type, shape and navigation tools on the
/// complex project (6000×4000, 31 layers), driven through `EditorSession` like the canvas does. Opt-in:
///
///     scripts/bench-lock.sh env CHROMA_BENCH_TOOLS=1 swift test -c release -Xswiftc -enable-testing --filter BenchSelectionTools
///
/// `CHROMA_BENCH_FORMAT=rgba16f` measures a 16-bit document. Reports `tools_<tool>_<phase>_{median,p95,max}_ms`.
/// The canvas is not attached, so this is the tools' own cost (no compositor work).
@MainActor
@Suite(.serialized) struct BenchSelectionTools {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["CHROMA_BENCH_TOOLS"] != nil

    private func session(_ doc: Document) -> EditorSession {
        let app = AppModel()
        return EditorSession(document: doc, name: "Tools Bench", app: app)
    }

    private func event(_ p: CGPoint, _ i: Int, clicks: Int = 1) -> ToolEvent {
        ToolEvent(location: p, viewLocation: p, modifiers: [], clickCount: clicks, timestamp: 0)
    }

    private func time(_ body: () -> Void) -> Double {
        let t = ContinuousClock.now
        body()
        return Bench.ms(since: t)
    }

    /// Drags `tool` along a diagonal; returns (down, per-drag times, up).
    private func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint, events: Int = 60)
        -> (Double, [Double], Double) {
        let down = time { tool.mouseDown(event(a, 0), s) }
        var drags: [Double] = []
        for i in 1...events {
            let t = Double(i) / Double(events)
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            drags.append(time { tool.mouseDragged(event(p, i), s) })
        }
        let up = time { tool.mouseUp(event(b, events + 1), s) }
        return (down, drags, up)
    }

    private func report(_ key: String, _ r: (Double, [Double], Double)) {
        Bench.report("tools_\(key)_down_ms", r.0)
        Bench.reportFrames("tools_\(key)_drag", r.1, max: true)
        Bench.report("tools_\(key)_up_ms", r.2)
    }

    @Test(.enabled(if: enabled)) func perEvent() throws {
        var doc = ResourceBenchmarks.makeProject("complex")
        let photo = try #require(doc.layers.first?.id)
        doc.setActiveLayer(photo)
        let s = session(doc)
        let a = CGPoint(x: 800, y: 600), b = CGPoint(x: 5200, y: 3400)

        for id in [ToolID.rectangularMarquee, .ellipticalMarquee, .lasso] {
            s.selectTool(id)
            report(id.rawValue, drag(s.activeTool, s, from: a, to: b))
            s.undo()
        }

        // Polygonal lasso: one click per vertex, then a double click.
        s.selectTool(.polygonalLasso)
        let lasso = s.activeTool
        var clicks: [Double] = []
        for i in 0..<24 {
            let angle = Double(i) / 24 * 2 * .pi
            let p = CGPoint(x: 3000 + cos(angle) * 1800, y: 2000 + sin(angle) * 1600)
            clicks.append(time { lasso.mouseDown(event(p, i), s); lasso.mouseUp(event(p, i), s) })
        }
        Bench.reportFrames("tools_polygonal_lasso_click", clicks, max: true)
        Bench.report("tools_polygonal_lasso_close_ms", time { _ = lasso.keyDown(.return, modifiers: [], s) })
        s.undo()

        // Magic wand: active layer and all layers.
        s.selectTool(.magicWand)
        let wand = s.activeTool
        for all in [false, true] {
            s.options.selection.wandSampleAllLayers = all
            let first = time { wand.mouseDown(event(CGPoint(x: 3000, y: 2000), 0), s); wand.mouseUp(event(CGPoint(x: 3000, y: 2000), 0), s) }
            Bench.report("tools_magic_wand\(all ? "_all" : "")_click_ms", first)
            s.undo()
        }
        s.options.selection.wandSampleAllLayers = false

        s.selectTool(.quickSelection)
        s.options.selection.quickSelectionDiameter = 60
        report("quick_selection", drag(s.activeTool, s, from: CGPoint(x: 1000, y: 1000), to: CGPoint(x: 1600, y: 1300)))
        s.undo()

        // Quick selection where every event floods new area: 100 px stripes on a 6000×4000 layer.
        do {
            let size = IntSize(width: 6000, height: 4000)
            var buffer = PixelBuffer(width: size.width, height: size.height, fill: RGBA(r: 0, g: 0, b: 1))
            for x in stride(from: 0, to: size.width, by: 200) {
                buffer.paste(PixelBuffer(width: 100, height: size.height, fill: RGBA(r: 1, g: 0, b: 0)), at: IntPoint(x: x, y: 0))
            }
            let layer = Layer.pixels("Stripes", buffer: buffer, format: ResourceBenchmarks.format)
            var striped = Document(size: size, pixelFormat: ResourceBenchmarks.format, layers: [layer])
            striped.setActiveLayer(layer.id)
            let q = session(striped)
            q.selectTool(.quickSelection)
            q.options.selection.quickSelectionDiameter = 10
            report("quick_selection_stripes", drag(q.activeTool, q, from: CGPoint(x: 50, y: 2000), to: CGPoint(x: 5950, y: 2000)))
        }

        s.selectTool(.eyedropper)
        report("eyedropper", drag(s.activeTool, s, from: a, to: b))
        s.options.paint.eyedropperSampleAllLayers = true
        report("eyedropper_all", drag(s.activeTool, s, from: a, to: b))
        s.options.paint.eyedropperSampleAllLayers = false

        // Crop: drag the bottom-right corner handle in, then commit.
        s.selectTool(.crop)
        let crop = s.activeTool
        let corner = CGPoint(x: 6000, y: 4000)
        report("crop_handle", drag(crop, s, from: corner, to: CGPoint(x: 5000, y: 3300)))
        Bench.report("tools_crop_commit_ms", time { crop.commitPending(s) })
        s.undo()

        for id in [ToolID.rectangle, .ellipse, .polygon, .line] {
            s.selectTool(id)
            report(id.rawValue, drag(s.activeTool, s, from: a, to: b))
            s.undo()
        }

        // Type: open the inline editor on a new point text layer and type 40 characters.
        s.selectTool(.text)
        s.options.vector.fontSize = 200
        let type = s.activeTool
        type.mouseDown(event(CGPoint(x: 600, y: 1200), 0), s)
        type.mouseUp(event(CGPoint(x: 600, y: 1200), 0), s)
        let id = try #require(s.textEditingLayerID)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1512, height: 900))
        let editor = InlineTextEditorController(session: s, layerID: id, hostView: host)
        var keys: [Double] = []
        for ch in "The quick brown fox jumps over the lazy".map(String.init) {
            keys.append(time { editor.insert(ch) })
        }
        Bench.reportFrames("tools_type_keystroke", keys, max: true)
        Bench.report("tools_type_commit_ms", time { editor.end(commit: true) })

        s.selectTool(.hand)
        s.viewSize = CGSize(width: 1512, height: 900)
        report("hand", drag(s.activeTool, s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 900, y: 700)))
        s.selectTool(.zoom)
        report("zoom_scrub", drag(s.activeTool, s, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 600, y: 200)))
    }
}
