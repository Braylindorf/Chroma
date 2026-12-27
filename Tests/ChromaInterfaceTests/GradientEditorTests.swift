import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Observation
import SwiftUI
import Testing

@Suite @MainActor struct GradientEditorTests {
    @Observable final class Model {
        var gradient = ColorGradient(name: "Three", stops: [.init(location: 0, color: .black), .init(location: 0.4, color: RGBA(r: 1, g: 0, b: 0)),
                                                            .init(location: 1, color: .white)])
        var commits = 0
    }
    private struct Host: View {
        @Bindable var model: Model
        var body: some View { GradientEditor(gradient: $model.gradient, onCommit: { model.commits += 1 }).padding() }
    }

    @Test func theDeleteKeyRemovesTheSelectedStopAndKeepsTwo() {
        _ = NSApplication.shared
        let model = Model()
        let panel = HostedPanel(Host(model: model), size: CGSize(width: 320, height: 160))
        defer { panel.close() }
        panel.window.makeFirstResponder(nil)
        // Tab until the stops have the keyboard: Delete does nothing anywhere else.
        for _ in 0..<12 where model.gradient.stops.count == 3 {
            panel.window.selectNextKeyView(nil)
            panel.settle()
            panel.key(.delete)
        }
        #expect(model.gradient.stops.map(\.location) == [0.4, 1] && model.commits == 1)
        panel.key(.delete)
        #expect(model.gradient.stops.count == 2 && model.commits == 1)
    }
}
