import AppKit
import ChromaCore
@testable import ChromaUI
import Observation
import SwiftUI
import Testing

@Suite @MainActor struct CurvesEditorTests {
    @Observable final class Model {
        var params: CurvesParams = {
            var p = CurvesParams()
            p.rgb = [CurvePoint(0, 0), CurvePoint(0.5, 0.7), CurvePoint(1, 1)]
            return p
        }()
        var commits = 0
    }

    private struct Host: View {
        @Bindable var model: Model
        var body: some View { CurvesEditor(params: $model.params, onCommit: { model.commits += 1 }).padding() }
    }

    @Test func theDeleteKeyRemovesTheSelectedInteriorPointAndKeepsEndpoints() {
        _ = NSApplication.shared
        let model = Model()
        let panel = HostedPanel(Host(model: model), size: CGSize(width: 280, height: 340))
        defer { panel.close() }
        panel.window.makeFirstResponder(nil)

        func sendRightBracket() {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: panel.window.windowNumber, context: nil,
                                 characters: "]", charactersIgnoringModifiers: "]",
                                 isARepeat: false, keyCode: 30).map(panel.window.sendEvent)
            }
            panel.settle()
        }

        // Tab until the curve graph has focus, then ] twice to select interior point 1 and Delete.
        for _ in 0..<12 where model.params.rgb.count == 3 {
            panel.window.selectNextKeyView(nil)
            panel.settle()
            sendRightBracket()
            sendRightBracket()
            panel.key(.delete)
        }
        #expect(model.params.rgb == [CurvePoint(0, 0), CurvePoint(1, 1)])
        // Selecting an endpoint and pressing Delete leaves both endpoints intact.
        sendRightBracket()
        panel.key(.delete)
        #expect(model.params.rgb.count == 2)
    }
}
