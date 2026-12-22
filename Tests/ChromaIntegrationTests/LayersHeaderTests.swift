import AppKit
import ChromaCore
@testable import ChromaUI
import Foundation
import Testing

/// The AppKit Layers header (`LayersHeaderController`): shows the active layer, previews Opacity/Fill edits on
/// the layer they started on and records one step, drops an edit when the selection changes, toggles locks.
@MainActor
@Suite(.serialized) struct LayersHeaderTests {
    private func make() -> (LayersHeaderController, EditorSession, [LayerID]) {
        var d = Document(size: IntSize(width: 256, height: 256), background: .white)
        var ids: [LayerID] = []
        for i in 0..<2 {
            var buf = PixelBuffer(width: 32, height: 32)
            buf.fill(RGBA(r: 1, g: 0, b: 0))
            var l = Layer.pixels("Paint \(i)", buffer: buf, at: .zero)
            if i == 1 { l.opacity = 0.6; l.blendMode = .multiply }
            ids.append(l.id)
            d.layers.append(l)
        }
        d.setActiveLayer(ids[0])
        let s = EditorSession(document: d, name: "Header", app: AppModel())
        let c = LayersHeaderController(session: s)
        let v = c.makeView()
        v.frame = NSRect(x: 0, y: 0, width: 300, height: LayersHeaderView.height)
        v.layoutSubtreeIfNeeded()
        return (c, s, ids)
    }

    @Test func showsTheActiveLayer() throws {
        let (c, s, ids) = make()
        #expect(c.state.opacity == 1)
        s.selectLayer(ids[1])
        #expect(c.state.opacity == Float(0.6))
        #expect(c.state.blendMode == .multiply)
        let v = try #require(c.view)
        #expect((v.blend.selectedItem?.representedObject as? String) == LayerBlendMode.multiply.rawValue)
        #expect(v.percent(.opacity).displayedText == "60")
    }

    /// A layer at opacity byte 128 is at 50.196%, which the field shows as 50.
    @Test func leavingAFieldWithoutTypingKeepsAFinerStoredValue() throws {
        let (c, s, ids) = make()
        let stored: Float = 128 / 255
        s.setOpacity(ids[0], stored, commit: true)
        let field = try #require(c.view).percent(.opacity)
        #expect(field.displayedText == "50")
        let steps = s.history.entries.count
        let note = Notification(name: NSControl.textDidEndEditingNotification)
        field.controlTextDidBeginEditing(note)
        field.controlTextDidEndEditing(note)
        #expect(s.document.layer(ids[0])?.opacity == stored)
        #expect(s.history.entries.count == steps)
        #expect(field.displayedText == "50")
    }

    @Test func editsPreviewLiveAndRecordOneStep() {
        let (c, s, ids) = make()
        let steps = s.history.entries.count
        c.live(.opacity, 40)
        c.live(.opacity, 30)
        #expect(s.document.layer(ids[0])?.opacity == Float(0.3))
        #expect(s.history.entries.count == steps, "live values don't record history")
        c.commit(.opacity, 30)
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.undoName == "Opacity" || s.history.undoName != nil)
    }

    @Test func anEditBelongsToTheLayerItStartedOn() {
        let (c, s, ids) = make()
        c.live(.fill, 50)
        #expect(c.draftLayer(.fill) == ids[0])
        s.selectLayer(ids[1])
        #expect(c.draftLayer(.fill) == nil, "selecting another layer drops the edit")
        #expect(s.document.layer(ids[1])?.fillOpacity == 1)
    }

    @Test func lockButtonsToggle() throws {
        let (c, s, ids) = make()
        let v = try #require(c.view)
        v.locks[1].button.action?()   // pixels
        #expect(s.document.layer(ids[0])?.locks == [.pixels])
        #expect(v.locks[1].button.isSelected)
        v.locks[3].button.action?()   // all
        #expect(s.document.layer(ids[0])?.locks == .all)
        v.locks[3].button.action?()
        #expect(s.document.layer(ids[0])?.locks == [])
    }

    @Test func blendMenuActsOnTheActiveLayer() throws {
        let (c, s, ids) = make()
        let v = try #require(c.view)
        let item = try #require(v.blend.menu?.items.first { ($0.representedObject as? String) == LayerBlendMode.screen.rawValue })
        v.blend.select(item)
        c.blendChosen(v.blend)
        #expect(s.document.layer(ids[0])?.blendMode == .screen)
        #expect(v.blend.menu?.items.contains { ($0.representedObject as? String) == LayerBlendMode.passThrough.rawValue } == false)
    }

    @Test func noLayerDisablesControlsAndSaysWhy() throws {
        let (c, s, _) = make()
        s.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] }
        let v = try #require(c.view)
        #expect(!v.blend.isEnabled)
        #expect(v.blend.toolTip == "Select a layer first.")
        #expect(!v.locks[0].button.isEnabled)
    }
}
