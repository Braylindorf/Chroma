import AppKit
import ChromaCore
@testable import ChromaUI
import Foundation
import Testing

/// The AppKit Layers header (`LayersHeaderController`): shows the active layer, previews Opacity/Fill edits on
/// the layer they started on and records one step, finishes edits when the selection changes, toggles locks.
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

    /// Types into a layer's Opacity field in a window of its own. Leaving the field is up to `body`.
    private func typing(_ text: String, body: (EditorSession, PercentControlView, NSTextView) throws -> Void) throws {
        let (c, s, _) = make()
        let view = try #require(c.view), percent = view.percent(.opacity)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 300, height: LayersHeaderView.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close(); c.detach() }
        func editable(_ v: NSView) -> NSTextField? {
            (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(editable).first
        }
        let field = try #require(editable(percent))
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try body(s, percent, editor)
    }

    /// The field keeps the focus after Return. The number typed for one layer is not for the next one.
    @Test(arguments: [true, false]) func aNewLayerDoesNotTakeTheNumberTypedForTheLastOne(pressesReturn: Bool) throws {
        try typing("50") { s, percent, editor in
            let old = s.document.activeLayerID
            #expect(s.document.activeLayer?.opacity == 0.5)
            if pressesReturn { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
            s.newLayer()
            #expect(s.history.entries.dropLast().last?.name == "Opacity")
            let steps = s.history.entries.count
            #expect(percent.displayedText == "100")
            editor.window?.makeFirstResponder(nil)
            #expect(s.document.activeLayerID != old && s.document.activeLayer?.opacity == 1 && s.history.entries.count == steps)
        }
    }

    /// 53% isn't exact in the layer's Float, and 50% is.
    @Test(arguments: [50, 53]) func aTypedNumberIsOneStepThatStaysUndone(number: Int) throws {
        try typing("\(number)") { s, percent, editor in
            let steps = s.history.entries.count
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(s.history.entries.count == steps + 1)
            editor.selectAll(nil)
            for digit in "\(number)" { editor.insertText(String(digit), replacementRange: editor.selectedRange()) }
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(s.history.entries.count == steps + 1, "the same number again changes nothing")
            s.undo()
            #expect(percent.displayedText == "100")
            editor.window?.makeFirstResponder(nil)
            #expect(s.document.activeLayer?.opacity == 1 && s.history.canRedo)
            s.redo()
            #expect(s.document.activeLayer?.opacity == Float(Double(number) / 100) && percent.displayedText == "\(number)")
        }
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
        let steps = s.history.entries.count
        c.live(.fill, 50)
        #expect(c.draftLayer(.fill) == ids[0])
        s.selectLayer(ids[1])
        #expect(c.draftLayer(.fill) == nil)
        #expect(s.document.layer(ids[0])?.fillOpacity == 0.5)
        #expect(s.history.current.document.layer(ids[0])?.fillOpacity == 0.5)
        #expect(s.history.entries.count == steps + 1)
        #expect(s.document.layer(ids[1])?.fillOpacity == 1)
        s.undo()
        #expect(s.document.layer(ids[0])?.fillOpacity == 1)
        s.redo()
        #expect(s.document.layer(ids[0])?.fillOpacity == 0.5)
    }

    @Test func returningToTheStartingOpacityBeforeChangingLayersAddsNoStep() {
        let (c, s, ids) = make()
        let steps = s.history.entries.count
        c.live(.opacity, 40)
        c.live(.opacity, 100)
        s.selectLayer(ids[1])
        #expect(c.draftLayer(.opacity) == nil)
        #expect(s.history.entries.count == steps)
        #expect(s.document.layer(ids[0])?.opacity == 1)
    }

    /// Dragging a label away and back is no edit, also when the stored value is finer than the number.
    @Test(arguments: [PercentKind.opacity, .fill], [Float(128) / 255, 0.53, 1]) func aLabelDraggedBackChangesNothing(_ kind: PercentKind, _ stored: Float) throws {
        let (c, s, ids) = make(), view = try #require(c.view)
        let value: WritableKeyPath<Layer, Float> = kind == .opacity ? \.opacity : \.fillOpacity
        s.perform("Setup") { $0.updateLayer(ids[0]) { $0[keyPath: value] = stored } }
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 300, height: LayersHeaderView.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close(); c.detach() }
        view.layoutSubtreeIfNeeded()
        let label = try #require(view.percent(kind).subviews.lazy.compactMap { $0 as? ScrubLabelView }.first)
        let steps = s.history.entries.count, place = label.convert(NSPoint(x: label.bounds.midX, y: label.bounds.midY), to: nil)
        func drag(_ offsets: [CGFloat]) throws {
            func send(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: place.x + x, y: place.y), modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            label.mouseDown(with: try send(.leftMouseDown, 0))
            for x in offsets { label.mouseDragged(with: try send(.leftMouseDragged, x)) }
            label.mouseUp(with: try send(.leftMouseUp, offsets.last ?? 0))
        }
        try drag([-20, -40, -20, 0])
        #expect(s.document.layer(ids[0])?[keyPath: value] == stored)
        c.finishEdit()
        #expect(s.document.layer(ids[0])?[keyPath: value] == stored && s.history.entries.count == steps)

        try drag([-20, -40])
        #expect(s.history.entries.count == steps + 1 && s.document.layer(ids[0])?[keyPath: value] == Float(((stored * 100).rounded() - 20) / 100))
        s.undo()
        #expect(s.document.layer(ids[0])?[keyPath: value] == stored)
    }

    /// Fill works on every kind of layer, because all of them draw with it.
    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .cmyk]) func fillIsAvailableOnEveryKindOfLayer(_ mode: ColorMode) throws {
        let size = IntSize(width: 8, height: 8)
        var document = mode == .cmyk ? Document(size: size, inkFormat: .cmyk8, profile: try .generic()) : Document(size: size, background: .white)
        if mode != .cmyk { document.colorMode = mode }
        let content = try #require(document.layers.first)
        func copy() -> Layer {
            var layer = content
            layer.id = LayerID()
            return layer
        }
        var passThrough = Layer.group("Pass Through", children: [copy()])
        passThrough.blendMode = .passThrough
        document.layers += [.group("Group", children: [copy()]), passThrough]
        if mode != .cmyk {
            document.layers += [.artboard("Board", Artboard(rect: IntRect(size: size), background: .color(.white)), children: [copy()]),
                                Layer(name: "Invert", content: .adjustment(.invert))]
        }
        let s = EditorSession(document: document, name: "Fill", app: AppModel()), c = LayersHeaderController(session: s), view = c.makeView()
        defer { c.detach() }
        for layer in document.layers {
            s.selectLayer(layer.id)
            let fill = view.percent(.fill)
            func field(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(field).first }
            #expect(field(fill)?.isEnabled == true && field(fill)?.toolTip == nil, "\(layer.name)")
            let steps = s.history.entries.count
            c.live(.fill, 40)
            c.commit(.fill, 40)
            #expect(s.document.layer(layer.id)?.fillOpacity == 0.4 && s.history.entries.count == steps + 1, "\(layer.name)")
            s.undo()
            #expect(s.document.layer(layer.id)?.fillOpacity == 1)
            s.redo()
            #expect(s.document.layer(layer.id)?.fillOpacity == 0.4)
        }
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
