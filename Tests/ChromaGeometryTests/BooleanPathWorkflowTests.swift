import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor @Suite(.serialized) struct BooleanPathWorkflowTests {
    nonisolated private static let modes = [ColorMode.rgb, .grayscale, .lab].flatMap { mode in
        mode.supportedDepths.map { (mode, $0) }
    }

    @Test(arguments: modes)
    func selectionFillMakeShapeAndPaintedHitAgree(configuration: (ColorMode, BitDepth)) throws {
        let (mode, depth) = configuration
        let size = IntSize(width: 32, height: 32)
        var doc = ChromaCore.Document(size: size, background: .clear)
        doc.convertColorMode(to: mode, depth: depth)
        let contour = Subpath(anchors: [CGPoint(x: 6, y: 6), CGPoint(x: 20, y: 6),
                                         CGPoint(x: 20, y: 20), CGPoint(x: 6, y: 20)].map { PathAnchor($0) },
                              isClosed: true, operation: .subtract)
        let path = VectorPath(name: "Cutout", subpaths: [contour])
        doc.editPath(path)
        let s = session(doc)
        let outside = IntPoint(x: 2, y: 2), inside = IntPoint(x: 10, y: 10)
        s.loadActivePathAsSelection(antiAlias: false)
        let selection = try #require(s.document.selection)
        #expect(selection.mask[outside.x, outside.y] == 255)
        #expect(selection.mask[inside.x, inside.y] == 0)
        s.undo()
        #expect(s.document.selection == nil)
        s.fillPath(color: .white, antiAlias: false)
        let filledLayer = try #require(s.document.activeLayer)
        #expect(filledLayer.raster?.pixel(atDocument: outside).w == 1)
        #expect(filledLayer.raster?.pixel(atDocument: inside).w == 0)
        s.undo()
        s.options.vector.fillColor = .white
        s.options.vector.shapeAntialiased = false
        s.makeShapeFromActivePath()
        let shape = try #require(s.document.activeLayer)
        guard case .shape(let parameters, _) = shape.content else {
            Issue.record("Expected an editable cubic shape")
            return
        }
        #expect(parameters.initialPathFillBounds == doc.bounds.cgRect)
        #expect(shape.raster?.pixel(atDocument: outside).w == 1)
        #expect(shape.raster?.pixel(atDocument: inside).w == 0)
        #expect(MoveTargeting.target(in: s.document.layers, at: outside, mode: .layer)?.id == shape.id)
        #expect(MoveTargeting.target(in: s.document.layers, at: inside, mode: .layer) == nil)
    }

    @Test func operationOnlyEditsInvalidateAvailabilityAndUndoRestoresIt() {
        let size = IntSize(width: 32, height: 32)
        var doc = ChromaCore.Document(size: size, background: .clear)
        let points = [CGPoint(x: 4, y: 4), CGPoint(x: 24, y: 4),
                      CGPoint(x: 24, y: 24), CGPoint(x: 4, y: 24)].map { PathAnchor($0) }
        let rectangle = Subpath(anchors: points, isClosed: true)
        let path = VectorPath(name: "Overlaid", subpaths: [rectangle, rectangle])
        doc.editPath(path)
        let s = session(doc)
        #expect(s.makePathShapeReason == nil)
        var excluded = path
        excluded.subpaths[1].operation = .exclude
        let change = excluded
        s.perform("Exclude") { $0.editPath(change) }
        #expect(s.makePathShapeReason != nil)
        s.makeShapeFromActivePath()
        #expect(s.document.allLayers.count == 1)
        #expect(s.history.currentIndex == 1)
        s.undo()
        #expect(s.makePathShapeReason == nil)
        s.redo()
        #expect(s.makePathShapeReason != nil)
    }

    private func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("boolean-path")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Boolean Path", app: app)
    }
}
