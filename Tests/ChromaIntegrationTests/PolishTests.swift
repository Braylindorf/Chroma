import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Snapping, text sizing and paragraph text through `EditorSession`, with the real tools.
@MainActor
@Suite(.serialized) struct PolishTests {
    let app = AppModel()

    func makeSession(_ w: Int = 400, _ h: Int = 300) -> EditorSession {
        app.openWindow = nil
        return app.createDocument(NewDocumentSpec(name: "Polish", size: IntSize(width: w, height: h)))
    }

    /// Runs `body` with the app-wide snap settings set to `settings`, restoring them afterwards.
    func withSnap(_ settings: SnapSettings, _ body: () throws -> Void) rethrows {
        let saved = SnapPreferences.shared.settings
        SnapPreferences.shared.settings = settings
        defer { SnapPreferences.shared.settings = saved }
        try body()
    }

    func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint, mods: ToolModifiers = []) {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods), s)
        for i in 1...10 {
            let t = CGFloat(i) / 10
            tool.mouseDragged(ToolEvent(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), modifiers: mods), s)
        }
        tool.mouseUp(ToolEvent(location: b, modifiers: mods), s)
    }

    func addBox(_ s: EditorSession, _ rect: IntRect) -> LayerID {
        let l = Layer.pixels("Box", buffer: PixelBuffer(width: rect.width, height: rect.height, fill: .black), at: rect.origin)
        s.addLayer(l, name: "Add")
        return l.id
    }

    @Test func moveSnapsToGuidesOnlyWhenTheyShow() {
        withSnap(SnapSettings()) {
            let s = makeSession()
            let id = addBox(s, IntRect(x: 20, y: 20, width: 40, height: 40))
            s.addGuide(.vertical, at: 120)
            s.viewport.zoom = 1
            let move = s.tool(for: .move)
            // The box's left edge goes from 20 to 116, 4 px short of the guide.
            drag(move, s, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 136, y: 40))
            #expect(s.document.layer(id)?.raster?.contentBounds()?.minX == 120)
            s.undo()
            s.showGuides = false
            drag(move, s, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 136, y: 40))
            #expect(s.document.layer(id)?.raster?.contentBounds()?.minX == 116, "hidden guides don't attract")
        }
    }

    @Test func snapMenuSettingTurnsSnappingOff() {
        var off = SnapSettings(); off.isEnabled = false
        withSnap(off) {
            let s = makeSession()
            let id = addBox(s, IntRect(x: 20, y: 20, width: 40, height: 40))
            s.viewport.zoom = 1
            drag(s.tool(for: .move), s, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 23, y: 40))
            #expect(s.document.layer(id)?.raster?.contentBounds()?.minX == 3, "no pull onto the canvas edge")
        }
    }

    @Test func snapSettingsPersist() throws {
        let defaults = TestDefaults.make("polish.tests")
        let a = SnapPreferences(defaults: defaults)
        a.settings.toLayers = false
        a.settings.showsSmartGuides = false
        let b = SnapPreferences(defaults: defaults)
        #expect(b.settings == a.settings)
    }

    @Test func guideDragSnapsToLayerEdges() {
        withSnap(SnapSettings()) {
            let s = makeSession()
            _ = addBox(s, IntRect(x: 50, y: 60, width: 100, height: 80))
            s.viewport.zoom = 1
            #expect(s.snappedGuidePosition(.vertical, at: CGPoint(x: 153, y: 10), modifiers: []) == 150)
            #expect(s.snappedGuidePosition(.horizontal, at: CGPoint(x: 10, y: 98.4), modifiers: []) == 100, "the box's center")
            #expect(s.snappedGuidePosition(.vertical, at: CGPoint(x: 153, y: 10), modifiers: .control) == 153, "⌃ places freely")
        }
    }

    @Test func typeToolDefaultsToACanvasSizedFont() throws {
        let s = makeSession(6016, 4016)
        app.toolOptions.vector = VectorOptions()
        let type = s.tool(for: .text)
        type.mouseDown(ToolEvent(location: CGPoint(x: 400, y: 600)), s)
        type.mouseUp(ToolEvent(location: CGPoint(x: 400, y: 600)), s)
        let id = try #require(s.textEditingLayerID)
        guard case .text(let t, _)? = s.document.layer(id)?.content else { Issue.record("not text"); return }
        #expect(t.fontSize == 180)
        s.textEditingLayerID = nil
    }

    @Test func convertPointAndParagraphTextWithHistory() throws {
        let s = makeSession(800, 600)
        var t = TextContent(string: "One two three four five six seven eight nine ten", fontName: "HelveticaNeue",
                            fontSize: 32, color: .black, alignment: .left, origin: CGPoint(x: 40, y: 40))
        t.boxSize = CGSize(width: 220, height: 400)
        let layer = Layer(name: "Text", content: .text(t, rendered: TextRenderer.render(t, colorSpace: s.document.colorSpace)))
        s.addLayer(layer, name: "Add")
        #expect(s.convertibleTextLayer?.isParagraph == true)
        #expect(s.convertTextUnavailableReason == nil)

        s.toggleParagraphText()
        #expect(s.history.current.name == "Convert to Point Text")
        guard case .text(let point, let raster)? = s.document.layer(layer.id)?.content else { Issue.record("not text"); return }
        #expect(point.boxSize == nil && point.string.contains("\n"))
        #expect(raster.contentBounds() != nil)
        #expect(s.convertibleTextLayer?.isParagraph == false)

        s.toggleParagraphText()
        #expect(s.history.current.name == "Convert to Paragraph Text")
        guard case .text(let back, _)? = s.document.layer(layer.id)?.content else { Issue.record("not text"); return }
        #expect(back.boxSize != nil)
        #expect(TextLayout(back).lines.count == TextLayout(point).lines.count)

        s.undo(); s.undo()
        guard case .text(let original, _)? = s.document.layer(layer.id)?.content else { Issue.record("not text"); return }
        #expect(original == t, "undo restores the paragraph text exactly")
    }

    @Test func convertNeedsATextLayer() {
        let s = makeSession()
        #expect(s.convertibleTextLayer == nil)
        #expect(s.convertTextUnavailableReason == "Select a text layer to convert it")
        let before = s.history.entries.count
        s.toggleParagraphText()
        #expect(s.history.entries.count == before)
    }
}
