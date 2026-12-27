import AppKit
import ChromaCore
@testable import ChromaTestSupport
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

    private static let shaped = [CurvePoint(0, 0), CurvePoint(0.25, 0.4), CurvePoint(0.75, 0.6), CurvePoint(1, 1)]

    /// The graph with its third point selected, as the assistive description reads it.
    private func editorWithThirdPointSelected() throws -> (Model, HostedPanel) {
        _ = NSApplication.shared
        let model = Model()
        model.params.rgb = Self.shaped
        let panel = HostedPanel(Host(model: model), size: CGSize(width: 280, height: 400), hasKeyboard: true)
        for _ in 0..<12 where graph(panel, "RGB")?.value.contains("selected") != true {
            panel.window.selectNextKeyView(nil)
            panel.settle()
            for _ in 0..<3 { type("]", keyCode: 30, in: panel) }
        }
        try #require(graph(panel, "RGB")?.value == "4 points, selected input 191, output 153")
        return (model, panel)
    }

    private func graph(_ panel: HostedPanel, _ channel: String) -> HostedPanel.Element? {
        panel.elements.first { $0.label == "\(channel) curve" }
    }

    private func type(_ characters: String, keyCode: UInt16, in panel: HostedPanel) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: panel.window.windowNumber, context: nil, characters: characters,
                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode).map(panel.window.sendEvent)
        }
        panel.settle()
    }

    @Test func clickingTheGraphAddsAPointAndDraggingItOffRemovesIt() throws {
        _ = NSApplication.shared
        let model = Model()
        model.params.rgb = CurvePoint.identity
        let panel = HostedPanel(Host(model: model), size: CGSize(width: 280, height: 400), hasKeyboard: true)
        defer { panel.close() }
        let frame = try #require(graph(panel, "RGB")?.frame)
        let point = NSPoint(x: frame.minX + frame.width * 0.75, y: frame.minY + frame.height * 0.5)
        panel.click(at: point)
        #expect(panel.wait { model.params.rgb.count == 3 })
        #expect(abs(model.params.rgb[1].x - 0.75) < 0.02 && abs(model.params.rgb[1].y - 0.5) < 0.02)
        #expect(graph(panel, "RGB")?.value.hasPrefix("3 points, selected input") == true)

        // The number fields that appear with a selection move the graph.
        let shown = try #require(graph(panel, "RGB")?.frame)
        func inHost(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            panel.host.convert(panel.window.convertPoint(fromScreen: NSPoint(x: x, y: y)), from: nil)
        }
        let x = shown.minX + shown.width * CGFloat(model.params.rgb[1].x)
        panel.drag(from: inHost(x, shown.midY), to: inHost(x, shown.maxY + 40))
        #expect(panel.wait { model.params.rgb == CurvePoint.identity })
        #expect(graph(panel, "RGB")?.value == "2 points")
    }

    @Test func emptyAndOutOfRangeChannelsEditThePointsThatRender() throws {
        let (model, panel) = try editorWithThirdPointSelected()
        defer { panel.close() }
        // Undo to an imported empty channel. Opening it must not create an edit.
        model.params.rgb = []
        try #require(panel.wait { graph(panel, "RGB")?.value == "2 points" })
        #expect(model.params.rgb.isEmpty && model.commits == 0)
        type("]", keyCode: 30, in: panel)
        try #require(graph(panel, "RGB")?.value == "2 points, selected input 0, output 0")
        panel.key(.upArrow)
        #expect(model.params.rgb == [CurvePoint(0, 1 / 255), CurvePoint(1, 1)])
        model.params.rgb = [CurvePoint(.nan, 0), CurvePoint(-1e20, 1e20)]
        try #require(panel.wait { graph(panel, "RGB")?.value == "1 point, selected input 0, output 255" })
        type("[", keyCode: 33, in: panel)
        panel.key(.downArrow)
        #expect(model.params.rgb == [CurvePoint(0, 1 - 1 / 255)])
    }

    @Test func editingCloselySpacedImportedPointsKeepsTheirOrderAndEndpoints() throws {
        let (model, panel) = try editorWithThirdPointSelected()
        defer { panel.close() }
        // An imported curve can have points just one input code apart.
        let points = [CurvePoint(0, 0), CurvePoint(253 / 255, 0.2), CurvePoint(254 / 255, 0.5), CurvePoint(1, 1)]
        model.params.rgb = points
        try #require(panel.wait { graph(panel, "RGB")?.value == "4 points, selected input 254, output 127" })
        type("\u{F702}", keyCode: 123, in: panel) // Left arrow
        #expect(model.params.rgb == points)
        panel.key(.upArrow)
        var raised = points
        raised[2].y += 1 / 255
        try #require(model.params.rgb == raised)

        // Move the cluster away from the edge so the press lands inside the graph.
        raised[1].x = 127 / 255
        raised[2].x = 128 / 255
        raised.insert(CurvePoint(129 / 255, 0.8), at: 3)
        model.params.rgb = raised
        try #require(panel.wait { graph(panel, "RGB")?.value.hasPrefix("5 points, selected input 128") == true })
        let frame = try #require(graph(panel, "RGB")?.frame)
        func inHost(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            panel.host.convert(panel.window.convertPoint(fromScreen: NSPoint(x: x, y: y)), from: nil)
        }
        let x = frame.minX + frame.width * CGFloat(raised[2].x)
        panel.drag(from: inHost(x, frame.midY), to: inHost(frame.midX - 40, frame.midY + 30))
        try #require(model.params.rgb.count == raised.count)
        #expect(model.params.rgb[2].y > raised[2].y)
        raised[2].y = model.params.rgb[2].y
        #expect(model.params.rgb == raised)
    }

    @Test func switchingToAShorterCurveClearsTheSelection() throws {
        let (_, panel) = try editorWithThirdPointSelected()
        defer { panel.close() }
        let red = try #require(panel.elements.first { $0.label == "Red" })
        panel.click(at: NSPoint(x: red.frame.midX, y: red.frame.midY))
        #expect(panel.wait { graph(panel, "Red")?.value == "2 points" })
    }

    @Test func aCurveReplacedFromOutsideClearsTheSelection() throws {
        let (model, panel) = try editorWithThirdPointSelected()
        defer { panel.close() }
        // Undo writes the parameters without going through the editor.
        model.params.rgb = CurvePoint.identity
        #expect(panel.wait { graph(panel, "RGB")?.value == "2 points" })
        // The old index stays cleared when the longer curve comes back.
        model.params.rgb = Self.shaped
        #expect(panel.wait { graph(panel, "RGB")?.value == "4 points" })
    }
}
