import AppKit
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

/// The number field panels and dialogs share, typed into in an offscreen window.
@MainActor @Suite(.serialized) struct NumericFieldTests {
    @Observable final class Model {
        var value: Double
        @ObservationIgnored var writes = 0
        @ObservationIgnored var commits = 0
        init(_ value: Double) { self.value = value }
    }

    private struct Host: View {
        let model: Model
        var body: some View {
            NumericField(value: Binding(get: { model.value }, set: { model.value = $0; model.writes += 1 }), range: 0...100,
                         accessibilityName: "Value", onCommit: { model.commits += 1 })
                .frame(width: 200, height: 60)
        }
    }

    private func field(in view: NSView?) -> NSTextField? {
        (view as? NSTextField) ?? view?.subviews.lazy.compactMap { field(in: $0) }.first
    }

    /// Focuses the field, types `text` over what is there if there is any, and leaves the field. With `change`, Return
    /// ends the typing and the number changes elsewhere while the field still has the focus.
    private func edit(_ model: Model, typing text: String?, then change: Double? = nil) throws {
        let panel = HostedPanel(Host(model: model), size: CGSize(width: 200, height: 60), hasKeyboard: true)
        defer { panel.close() }
        var found: NSTextField?
        #expect(panel.wait { found = field(in: panel.host); return found?.window != nil })
        let field = try #require(found)
        #expect(field.stringValue == NumberText.format(model.value, precision: 0))
        #expect(panel.window.makeFirstResponder(field))
        panel.settle()
        let editor = try #require(panel.window.firstResponder as? NSTextView)
        if let text {
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            #expect(panel.wait { field.stringValue.isEmpty })
            panel.settle()
            editor.insertText(text, replacementRange: editor.selectedRange())
            #expect(panel.wait { model.value == NumberText.parse(text) })
        }
        if let change {
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            panel.settle()
            model.value = change
            #expect(panel.wait { field.stringValue == NumberText.format(change, precision: 0) })
        }
        panel.settle()
        try #require(panel.window.firstResponder === editor, "the field lost the focus before it was left")
        panel.window.makeFirstResponder(nil)
        panel.settle()
    }

    @Test func leavingWithoutTypingKeepsAFinerStoredValue() throws {
        let model = Model(128.0 / 255 * 100)
        try edit(model, typing: nil)
        #expect(model.value == 128.0 / 255 * 100)
        #expect(model.writes == 0 && model.commits == 0)
    }

    /// Halfway between two numbers a field can show, such as 1⅛ inches with two decimals.
    @Test(arguments: [(1.125, 2), (0.25, 1), (-0.625, 2), (1.115, 2), (10.5, 0), (128.0 / 255 * 100, 1)])
    func theShownNumberIsTheRoundedOne(value: Double, precision: Int) throws {
        let shown = try #require(NumberText.parse(NumberText.format(value, precision: precision)))
        #expect(shown == NumberText.quantize(value, precision: precision))
    }

    @Test func aTypedNumberIsWrittenAndCommittedOnce() throws {
        let model = Model(128.0 / 255 * 100)
        try edit(model, typing: "33")
        #expect(model.value == 33)
        #expect(model.commits == 1)
    }

    /// The number the field shows is entered on purpose, over the finer one behind it.
    @Test func typingTheShownNumberReplacesAFinerOne() throws {
        let model = Model(5.4)
        try edit(model, typing: "5")
        #expect(model.value == 5 && model.commits == 1)
    }

    /// Another layer, undo or a command changes the number while the field still has the focus.
    @Test(arguments: [nil, "33"], [80, 128.0 / 255 * 100]) func aNumberSetElsewhereStaysWhenTheFieldIsLeft(typed: String?, change: Double) throws {
        let model = Model(45)
        try edit(model, typing: typed, then: change)
        #expect(model.value == change)
        #expect(model.commits == (typed == nil ? 0 : 1))
    }

    /// The AppKit field of the Properties panel: a canvas width is typed, then the canvas is turned.
    @Test func aSizeSetElsewhereStaysWhenThePropertiesFieldIsLeft() {
        let field = UnitFieldView(name: "Width")
        var commits: [Double] = []
        func show(_ v: Double) { field.show(v, precision: 0, unit: "px", range: 1...1000) }
        field.onCommit = { commits.append($0); show($0) }
        show(300)
        let note = Notification(name: NSControl.textDidEndEditingNotification)
        field.controlTextDidBeginEditing(note)
        field.enter("500")
        #expect(commits == [500] && field.text == "500")
        show(200)
        #expect(field.text == "200")
        field.controlTextDidEndEditing(note)
        #expect(commits == [500] && field.text == "200")
    }
}
