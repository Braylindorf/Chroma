import AppKit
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

    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }

    private func pump(_ seconds: Double = 0.1) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            spin()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func field(in view: NSView?) -> NSTextField? {
        (view as? NSTextField) ?? view?.subviews.lazy.compactMap { field(in: $0) }.first
    }

    /// Focuses the field, types `text` if there is any, and leaves the field.
    private func edit(_ model: Model, typing text: String?) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 200, height: 60), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(model: model))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await pump()
        let field = try #require(field(in: window.contentView))
        #expect(field.stringValue == "50")
        #expect(window.makeFirstResponder(field))
        await pump()
        if let text {
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            await pump()
        }
        window.makeFirstResponder(nil)
        await pump()
    }

    @Test func leavingWithoutTypingKeepsAFinerStoredValue() async throws {
        let model = Model(128.0 / 255 * 100)
        try await edit(model, typing: nil)
        #expect(model.value == 128.0 / 255 * 100)
        #expect(model.writes == 0 && model.commits == 0)
    }

    @Test func aTypedNumberIsWrittenAndCommittedOnce() async throws {
        let model = Model(128.0 / 255 * 100)
        try await edit(model, typing: "33")
        #expect(model.value == 33)
        #expect(model.commits == 1)
    }
}
