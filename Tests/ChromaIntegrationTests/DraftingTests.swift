import AppKit
@testable import ChromaUI
import SwiftUI
import Testing

/// A panel control's draft: it shows a drag, records one step, and gives way to changes from elsewhere.
@MainActor @Suite(.serialized) struct DraftingTests {
    @Observable final class Model {
        var value = 1
        var steps: [Int] = []
        @ObservationIgnored var binding: Binding<Int>?
        @ObservationIgnored var commit: () -> Void = {}
        var shown: Int? { binding?.wrappedValue }
    }

    struct Control: View {
        var model: Model
        var body: some View {
            Drafting(source: model.value, apply: { value, commit in
                if commit { model.value = value; model.steps.append(value) }
            }, content: { binding, commit in
                let _ = (model.binding = binding, model.commit = commit)
                Text("\(binding.wrappedValue)")
            })
        }
    }

    private func settle(_ host: NSView) {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    @Test(arguments: [[2, 3], [2, 1]]) func aFinishedDragGivesWayToALaterChange(drag: [Int]) {
        let model = Model()
        let host = NSHostingView(rootView: Control(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        settle(host)
        for value in drag {
            model.binding?.wrappedValue = value
            settle(host)
            #expect(model.shown == value)
        }
        model.commit()
        settle(host)
        #expect(model.steps == (drag.last == 1 ? [] : [3]))
        model.value = 7   // undo, or another panel
        settle(host)
        #expect(model.shown == 7)
    }
}
