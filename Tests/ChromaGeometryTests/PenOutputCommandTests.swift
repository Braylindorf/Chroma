import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

/// `EditorSession.setPenOutput`, the command behind Path | Shape.
@MainActor @Suite struct PenOutputCommandTests {
    @Test func nativeInksRefuseShape() throws {
        let ink = Document(size: PenShapeFixture.size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        let s = try PenShapeFixture(ink).session
        #expect(s.penShapeReason == "Shape layers are unavailable in native CMYK.")
        s.setPenOutput(.shape)
        #expect(s.options.vector.penOutput == .path && s.statusMessage == "Shape layers are unavailable in native CMYK.")
    }

    @Test func choosingTheOtherOutputEndsTheContour() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(20, 20)
        s.setPenOutput(.shape)
        #expect(f.names == ["Base", "Shape 1"], "choosing Shape again changes nothing")
        f.click(60, 20)
        s.setPenOutput(.path)
        s.setPenOutput(.shape)
        f.click(60, 60)
        #expect(f.names == ["Base", "Shape 1", "Shape 2"])
        s.setPenOutput(.path)
        #expect(f.names == ["Base", "Shape 1"] && f.outline?.first?.anchors.count == 2)
        f.checkSettled()
    }
}
