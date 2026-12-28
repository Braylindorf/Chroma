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

    // MARK: Dragging a label

    private struct Rows: View {
        let model: Model
        let kind: Label
        var body: some View {
            let value = Binding(get: { model.value }, set: { model.value = $0; model.writes += 1 }), commit = { model.commits += 1 }
            VStack {
                switch kind {
                case .row: NumericSliderRow(label: "Amount", value: value, range: 0...100, onCommit: commit)
                case .field: LabeledNumberField(label: "Amount", value: value, range: 0...100, onCommit: commit)
                case .whole: NumericSliderRow(label: "Amount", value: value.whole(), range: 0...100, onCommit: commit)
                case .percent: LabeledNumberField(label: "Amount", value: value.inPercent(), range: 0...100, onCommit: commit)
                case .letters: CharacterNumberRow(label: "Amount", value: model.value, first: model.value, range: 0...100, unit: "px", perPoint: 1,
                                                  help: "Amount", set: { value.wrappedValue = $0 }, onCommit: commit)
                case .options: ScrubField(label: "Amount", value: value, range: 0...100, help: "Amount")
                }
            }
            .frame(width: 200, height: 60, alignment: .leading)
        }
    }
    enum Label: CaseIterable, Sendable { case row, field, whole, percent, letters, options }

    /// A drag that comes back leaves the value behind the number as it was. One that ends elsewhere sets the number there.
    @Test(arguments: Label.allCases, [128.0 / 255, 0.53, 29.0 / 255]) func aLabelDraggedBackKeepsAFinerStoredValue(_ kind: Label, _ fraction: Double) throws {
        let stored = kind == .percent ? fraction : fraction * 100
        for back in [true, false] {
            let model = Model(stored)
            let panel = HostedPanel(Rows(model: model, kind: kind), size: CGSize(width: 200, height: 60), hasKeyboard: true)
            defer { panel.close() }
            func isLabel(_ e: HostedPanel.Element) -> Bool { e.role == .staticText && (e.value == "Amount" || e.label == "Amount") }
            // The options bar's label is only for the mouse. It is at the left edge.
            let place: CGPoint
            if kind == .options {
                try #require(panel.wait { panel.field("Amount") != nil })
                place = CGPoint(x: 10, y: panel.host.bounds.midY)
            } else {
                try #require(panel.wait { panel.elements.contains(where: isLabel) })
                let label = try #require(panel.elements.first(where: isLabel)).frame
                let p = panel.host.convert(panel.window.convertPoint(fromScreen: NSPoint(x: label.midX, y: label.midY)), from: nil)
                place = CGPoint(x: p.x, y: panel.host.isFlipped ? p.y : panel.host.bounds.height - p.y)
            }
            func right(_ x: CGFloat) -> CGPoint { CGPoint(x: place.x + x, y: place.y) }
            panel.drag(through: [place, right(4), right(12)] + (back ? [right(5), place] : []))
            #expect(model.writes > 0, "the drag changed the value on its way")
            if back {
                #expect(model.value == stored)
            } else {
                let number = (model.value * (kind == .percent ? 100 : 1))
                #expect(model.value > stored && abs(number - number.rounded()) < 1e-9)
            }
            if kind != .options { #expect(model.commits == 1, "one end for one drag") }
        }
    }

    /// A press that hardly moves changes nothing.
    @Test func aLabelThatShowsTheSameNumberAllAlongWritesNothing() throws {
        let model = Model(128.0 / 255 * 100)
        let panel = HostedPanel(Rows(model: model, kind: .field), size: CGSize(width: 200, height: 60), hasKeyboard: true)
        defer { panel.close() }
        func isLabel(_ e: HostedPanel.Element) -> Bool { e.role == .staticText && (e.value == "Amount" || e.label == "Amount") }
        try #require(panel.wait { panel.elements.contains(where: isLabel) })
        let label = try #require(panel.elements.first(where: isLabel)).frame
        let p = panel.host.convert(panel.window.convertPoint(fromScreen: NSPoint(x: label.midX, y: label.midY)), from: nil)
        let place = CGPoint(x: p.x, y: panel.host.isFlipped ? p.y : panel.host.bounds.height - p.y)
        panel.drag(through: [place, CGPoint(x: place.x, y: place.y + 3), place])
        #expect(model.value == 128.0 / 255 * 100 && model.writes == 0 && model.commits == 0)
    }

    /// Every fraction a file can have, through a percentage and back.
    @Test func aPercentageSetsTheFractionItShows() {
        for n in 0...255 {
            let model = Model(Double(n) / 255)
            let binding = Binding(get: { model.value }, set: { model.value = $0 }), percent = binding.inPercent(), shown = percent.wrappedValue
            percent.wrappedValue = 12
            #expect(model.value == 0.12)
            percent.wrappedValue = shown
            #expect(model.value == Double(n) / 255, "\(n)")
        }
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
