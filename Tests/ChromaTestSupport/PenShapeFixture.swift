import ChromaCore
@testable import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

extension VectorOptions {
    /// These options as saved with the Pen tools drawing shapes.
    func drawingPenShapes() throws -> Self {
        var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any])
        saved["penOutput"] = "shape"
        return try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: saved))
    }
}

/// A session driven with tool events, as the canvas sends them.
@MainActor
struct PenShapeFixture {
    let session: EditorSession
    static let size = IntSize(width: 120, height: 100)
    static let base = Layer.pixels("Base", format: .rgba8)

    init(_ document: ChromaCore.Document, shapes: Bool = false) throws {
        let defaults = TestDefaults.make("pen-shape")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        if shapes { app.toolOptions.vector = try app.toolOptions.vector.drawingPenShapes() }
        session = EditorSession(document: document, name: "Pen shape", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 2, center: .zero)
    }

    init(shapes: Bool, format: PixelFormat = .rgba8) throws {
        var document = ChromaCore.Document(size: Self.size, pixelFormat: format, background: .clear)
        document.layers[0].name = "Base"
        try self.init(document, shapes: shapes)
    }

    var tool: any Tool { session.activeTool }
    var active: Layer? { session.document.activeLayer }
    var shape: ShapeContent? { if case .shape(let shape, _)? = active?.content { shape } else { nil } }
    var raster: RasterContent? { active?.raster }
    var outline: [Subpath]? { Self.outline(active) }
    var names: [String] { session.document.allLayers.map(\.name) }
    var step: Int { session.history.currentIndex }

    static func outline(_ layer: Layer?) -> [Subpath]? {
        guard case .shape(let shape, _)? = layer?.content, case .cubicPath(let outline) = shape.kind else { return nil }
        return outline.subpaths
    }

    func down(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = [], count: Int = 1) {
        tool.mouseDown(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers, clickCount: count), session)
    }
    func drag(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseDragged(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func up(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseUp(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func move(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseMoved(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func click(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = [], count: Int = 1) {
        down(x, y, modifiers, count: count)
        up(x, y, modifiers)
    }
    func dragged(_ from: CGPoint, _ to: CGPoint, _ modifiers: ToolModifiers = []) {
        down(from.x, from.y, modifiers)
        drag(to.x, to.y, modifiers)
        up(to.x, to.y, modifiers)
    }
    @discardableResult func key(_ key: ToolKey, _ modifiers: ToolModifiers = []) -> Bool { tool.keyDown(key, modifiers: modifiers, session) }

    func alpha(_ x: Int, _ y: Int) -> Float { raster?.pixel(atDocument: IntPoint(x: x, y: y)).w ?? -1 }

    /// The document the tool draws over, and nothing else, is in the window, committed and in history.
    func checkSettled(_ when: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!tool.hasPendingState, "\(when)", sourceLocation: sourceLocation)
        let live = DocPrint(session.document)
        #expect(live == DocPrint(session.committedDocument), "\(when): uncommitted edits", sourceLocation: sourceLocation)
        #expect(live.ignoringActive == DocPrint(session.history.current.document).ignoringActive, "\(when): not the history state",
                sourceLocation: sourceLocation)
    }

    /// The layer's pixels are what its geometry draws.
    func checkPixels(_ when: String = "", sourceLocation: SourceLocation = #_sourceLocation) throws {
        let shape = try #require(shape, sourceLocation: sourceLocation), drawn = try #require(raster, sourceLocation: sourceLocation)
        let fresh = ShapeRenderer.render(shape, colorSpace: session.document.colorSpace, format: session.document.pixelFormat)
        let area = IntRect(x: -60, y: -60, width: 300, height: 300)
        #expect(drawn.read(documentRect: area).data == fresh.read(documentRect: area).data, "\(when)", sourceLocation: sourceLocation)
        #expect(drawn.surface.format == fresh.surface.format, "\(when)", sourceLocation: sourceLocation)
    }
}
