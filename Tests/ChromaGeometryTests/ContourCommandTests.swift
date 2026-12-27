import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Observation
import Synchronization
import Testing

/// What stands behind Path Selection's contour controls: the session's commands, the tool's own refusals and when the
/// interface hears about the contours that are selected.
@MainActor @Suite(.serialized) struct ContourCommandTests {
    private static func square(_ x: CGFloat, _ y: CGFloat) -> Subpath {
        Subpath(anchors: [(x, y), (x + 40, y), (x + 40, y + 40), (x, y + 40)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
    }
    private static let pair = [square(10, 10), square(30, 30)]

    private func fixture(shape: Bool, _ subpaths: [Subpath] = pair) throws -> PenShapeFixture {
        var document = ChromaCore.Document(size: IntSize(width: 160, height: 140), background: .clear)
        if shape {
            let content = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: subpaths))), rect: .zero, fill: .white)
            let layer = Layer(name: "Curve", content: .shape(content, rendered: ShapeRenderer.render(content, colorSpace: document.colorSpace, format: document.pixelFormat)))
            document.layers.append(layer)
            document.setActiveLayer(layer.id)
        } else {
            document.editPath(VectorPath(name: "Work Path", subpaths: subpaths))
        }
        let f = try PenShapeFixture(document)
        f.session.setActiveTool(.pathSelection)
        return f
    }

    /// Each command at the session, and again in the tool past the session's check.
    private func commands(_ s: EditorSession) -> [() -> Void] {
        [{ s.setContourOperation(.subtract) }, { PathTools.setOperation(.subtract, in: s) },
         { s.mergeContours() }, { PathTools.mergeContours(in: s) }]
    }

    @Test func commandsRefuseWhatTheControlsDo() throws {
        for (reason, change) in [
            ("“Curve” is locked.", { (s: EditorSession, id: LayerID) in s.setLocks(id, [.pixels]) }),
            ("“Curve” is locked. Unlock its position to move or resize it.", { s, id in s.setLocks(id, [.position]) }),
            ("The layer is hidden.", { s, id in s.setVisibility(id, false) })
        ] {
            let f = try fixture(shape: true), s = f.session
            f.click(60, 60)
            change(s, try #require(f.active?.id))
            let before = DocPrint(s.document), step = f.step
            for (i, command) in commands(s).enumerated() {
                s.showMessage("")
                command()
                #expect(s.statusMessage == reason, "\(i)")
                #expect(DocPrint(s.document) == before && f.step == step && !f.tool.hasPendingState)
            }
        }
        let empty = try PenShapeFixture(shapes: false), s = empty.session
        for command in commands(s) {
            s.showMessage("")
            command()
            #expect(s.statusMessage == "Draw or select a path first." && empty.step == 0)
        }
    }

    @Test func commandsNeedASelectedContourAndSomethingToMerge() throws {
        for shape in [false, true] {
            let f = try fixture(shape: shape, [Self.square(10, 10)]), s = f.session
            let expected = ["Click a contour to select it first.", "Click a contour to select it first.",
                            "The contours are already merged.", "The contours are already merged."]
            for (command, reason) in zip(commands(s), expected) {
                s.showMessage("")
                command()
                #expect(s.statusMessage == reason && f.step == 0)
            }
            f.checkSettled()
        }
    }

    /// A path beyond these limits can't be saved with operations, so it can't get one.
    @Test func aPathTooLargeForOperationsRefuses() throws {
        let anchors = (0...CubicOutline.elementLimit).map { PathAnchor(CGPoint(x: 10 + Double($0 % 40), y: 10 + Double($0 / 40))) }
        let f = try fixture(shape: false, [Subpath(anchors: anchors, isClosed: true)]), s = f.session
        f.click(10, 10)
        #expect(s.selectedContours == [0])
        for command in commands(s) {
            s.showMessage("")
            command()
            #expect(s.statusMessage == ShapeOutlineEditor.unsupported && f.step == 0)
        }
    }

    /// The interface hears once, on release, and only when other contours are selected.
    @Test(arguments: [false, true]) func dragsDoNotRefreshTheOptionsBar(shape: Bool) throws {
        let f = try fixture(shape: shape), s = f.session
        f.click(60, 60)
        #expect(s.selectedContours == [1])
        let changes = Mutex(0)
        func watch() {
            withObservationTracking {
                _ = s.selectedContours
                _ = s.structureRevision
            } onChange: { changes.withLock { $0 += 1 } }
        }
        watch()
        f.down(20, 20)
        for i in 1...50 { f.drag(20 + CGFloat(i), 20) }
        #expect(changes.withLock { $0 } == 0)
        #expect(s.selectedContours == [1], "what was selected before the press")
        f.up(70, 20)
        #expect(changes.withLock { $0 } == 1 && s.selectedContours == [0] && f.step == 1)
        s.undo()
        #expect(s.selectedContours.isEmpty)
        // Deselecting, another path and another tool's edit each clear it.
        f.click(60, 60)
        #expect(s.selectedContours == [1])
        f.click(140, 10)
        #expect(s.selectedContours.isEmpty)
        f.click(60, 60)
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 10, y: 10), CGPoint(x: 5, y: 5))
        #expect(s.selectedContours.isEmpty)
    }
}
