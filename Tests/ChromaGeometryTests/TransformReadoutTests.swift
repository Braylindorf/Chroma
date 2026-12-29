import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// What the open box tells the options bar and the canvas while it changes.
@MainActor
@Suite(.serialized) struct TransformReadoutTests {
    private let size = IntSize(width: 260, height: 220)

    /// The fields follow a drag at the ruler's pace, and hold the exact end.
    @Test func theFieldsFollowADragWithoutAnUpdatePerEvent() throws {
        let scene = try TransformNumbersWorkflowTests.Scene(.pixels, size: size)
        defer { scene.close() }
        let box = try #require(scene.quad.flatMap(TransformNumbersWorkflowTests.Box.init)), s = scene.session, tool = s.activeTool
        let readout = try #require(SelectionTools.transformReadout(s))
        let corner = box.rect.corners[2]
        tool.mouseDown(ToolEvent(location: corner, modifiers: .control), s)
        var updates = 0
        for i in 1...100 {
            let before = readout.numbers
            let p = corner + CGPoint(x: Double(i) * 0.48, y: Double(i) * 0.36)
            tool.mouseDragged(ToolEvent(location: p, modifiers: .control, timestamp: Double(i) / 100), s)
            if readout.numbers != before { updates += 1 }
            if i == 50 { #expect(scene.bar.wait { (scene.value("W").flatMap { Double($0.dropLast()) } ?? 0) > 140 }) }
        }
        #expect((20...35).contains(updates), "\(updates) updates in a second")
        tool.mouseUp(ToolEvent(location: corner + CGPoint(x: 48, y: 36), modifiers: .control, timestamp: 1.001), s)
        #expect(scene.bar.wait { scene.value("W") == "200%" && scene.value("H") == "200%" })
        #expect(scene.value("X") == "88px" && scene.value("Y") == "86px")
    }

    /// The canvas draws the point with the box, in the same frame. Moving it sends the same pixels again.
    @Test func thePointTravelsWithThePreview() throws {
        let scene = try TransformNumbersWorkflowTests.Scene(.several, size: size)
        defer { scene.close() }
        try #require(scene.type("120", into: "X"))
        let first = try #require(scene.session.transformPreview)
        #expect(first.referencePoint == CGPoint(x: 120, y: first.quad.reduce(.zero, +).y / 4))
        try #require(scene.bar.press("Bottom right reference point"))
        let moved = try #require(scene.session.transformPreview)
        #expect(moved.referencePoint == first.quad[2] && moved.quad == first.quad && moved.revision != first.revision)
        #expect(moved.source.id == first.source.id && moved.displayBounds == first.displayBounds)
        #expect(moved.additionalLayers.map(\.source.id) == first.additionalLayers.map(\.source.id))
        scene.session.activeTool.cancelPending(scene.session)
        #expect(scene.session.transformPreview == nil)
    }
}
