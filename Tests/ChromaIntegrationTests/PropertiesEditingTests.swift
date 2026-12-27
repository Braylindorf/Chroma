import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Properties edits that meet a transform still open on the canvas, and layers whose pixels are locked. The real
/// panel is hosted offscreen and used through its accessibility elements.
@MainActor
@Suite(.serialized) struct PropertiesEditingTests {
    // MARK: A pending transform

    /// The transform finishes as its own step, and the edit changes only the field that was edited.
    @Test(arguments: ["type", "slider"]) func aShapeKeepsThePlaceItsPendingTransformGaveIt(_ way: String) async throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 4), rect: CGRect(x: 20, y: 30, width: 60, height: 40), fill: .black)
        shape.stroke = RGBA(r: 1, g: 0, b: 0)
        shape.strokeWidth = 4
        let p = try Panel(.shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: Document(size: IntSize(width: 1, height: 1)).colorSpace)),
                          shows: "Stroke width")
        defer { p.close() }
        p.transform(by: CGPoint(x: 7, y: 22))
        #expect(p.steps.isEmpty)
        if way == "type" {
            #expect(p.panel.type("10", into: "Stroke width"))
        } else {
            // Two steps of one control: the second starts from what the first left.
            #expect(p.panel.step("Stroke width", up: true) && p.panel.step("Stroke width", up: true))
        }
        #expect(p.outline == CGRect(x: 27, y: 52, width: 60, height: 40))
        #expect((p.shape?.strokeWidth ?? 0) > 4 && p.shape?.kind == shape.kind && p.shape?.fill == shape.fill)
        // A slider records its steps once they stop.
        #expect(await eventually { p.steps.last == "Edit Shape" }, "\(p.steps)")
        #expect(p.steps.first == "Free Transform" && p.steps.dropFirst().allSatisfy { $0 == "Edit Shape" }, "\(p.steps)")
        for _ in p.steps.dropFirst() { p.session.undo() }
        #expect(p.shape?.strokeWidth == 4)
        #expect(p.outline == CGRect(x: 27, y: 52, width: 60, height: 40), "undoing the stroke keeps the transform")
    }

    @Test func typeKeepsThePlaceItsPendingTransformGaveIt() throws {
        let text = TextContent(string: "Ham", fontSize: 40, origin: CGPoint(x: 20, y: 30))
        let space = Document(size: IntSize(width: 1, height: 1)).colorSpace
        let p = try Panel(.text(text, rendered: TextRenderer.render(text, colorSpace: space)), shows: "Size")
        defer { p.close() }
        let before = try #require(p.ink)
        p.transform(by: CGPoint(x: 11, y: 13))
        #expect(p.panel.type("200", into: "Tracking"))
        let after = try #require(p.ink)
        #expect(p.text?.tracking == 200 && p.text?.fontSize == 40)
        #expect(after.x == before.x + 11 && after.y == before.y + 13, "\(before) \(after)")
        #expect(p.steps == ["Free Transform", "Edit Type"], "\(p.steps)")
    }

    // MARK: Locked layers

    enum Locked: String, CaseIterable { case adjustment, fill, text, shape }

    @Test(arguments: Locked.allCases) func aLockedLayersSettingsStayAsTheyAre(_ kind: Locked) throws {
        let space = Document(size: IntSize(width: 1, height: 1)).colorSpace
        let text = TextContent(string: "Ham", fontSize: 40, origin: CGPoint(x: 20, y: 30))
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 20, y: 30, width: 60, height: 40), fill: .black)
        let (content, control): (LayerContent, String) = switch kind {
        case .adjustment: (.adjustment(.brightnessContrast(.init())), "Brightness")
        case .fill: (.solidColor(RGBA(r: 1, g: 0, b: 0)), "Hue")
        case .text: (.text(text, rendered: TextRenderer.render(text, colorSpace: space)), "Size")
        case .shape: (.shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space)), "Shape X")
        }
        let p = try Panel(content, shows: control)
        defer { p.close() }
        #expect(p.enabled(control) == true)
        func edit() {
            switch kind {
            case .adjustment: p.session.updateAdjustment(p.id, .brightnessContrast(.init(brightness: 40)), commit: true)
            case .fill: p.session.updateSolidColor(p.id, .black, commit: true)
            case .text: p.session.updateText(p.id, TextContent(string: "Eggs"), commit: "Edit Type")
            case .shape: p.session.updateShape(p.id, ShapeContent(kind: .ellipse, rect: .zero, fill: .white), commit: "Edit Shape")
            }
        }
        p.session.perform("Lock") { $0.updateLayer(p.id) { $0.locks = .pixels } }
        #expect(p.panel.wait { p.enabled(control) == false })
        let steps = p.steps, drawn = p.session.document.layer(p.id)
        edit()
        #expect(p.steps == steps && p.session.statusMessage == "“Layer” is locked.")
        #expect(p.describe(p.session.document.layer(p.id)) == p.describe(drawn))
        p.session.perform("Unlock") { $0.updateLayer(p.id) { $0.locks = [] } }
        #expect(p.panel.wait { p.enabled(control) == true })
        edit()
        #expect(p.steps.count == steps.count + 2 && p.describe(p.session.document.layer(p.id)) != p.describe(drawn))
    }

    // MARK: Support

    @MainActor private final class Panel {
        let session: EditorSession
        let id: LayerID
        let panel: HostedPanel

        init(_ content: LayerContent, shows control: String) throws {
            let app = AppModel()
            app.openWindow = nil
            var d = Document(size: IntSize(width: 240, height: 160), background: .white)
            let layer = Layer(name: "Layer", content: content)
            id = layer.id
            d.layers.append(layer)
            d.setActiveLayer(id)
            session = EditorSession(document: d, name: "Properties", app: app)
            let controller = PropertiesController(session: session, app: app, prefs: CanvasPreferences(defaults: TestDefaults.make("properties")))
            panel = HostedPanel(Host(controller: controller), size: CGSize(width: 300, height: 900))
            let shown = panel.wait { panel.elements.contains { $0.label == control } }
            if !shown { panel.close() }
            try #require(shown, "Properties has no control called \(control)")
        }

        private struct Host: NSViewRepresentable {
            let controller: PropertiesController
            func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
            func updateNSView(_ view: PropertiesPanelView, context: Context) {}
        }

        func close() { panel.close() }
        /// Whether every element of a control can be used, or none can. Nil for a mix, or for no such control.
        func enabled(_ label: String) -> Bool? {
            let states = Set(panel.elements.filter { $0.label == label }.map { $0.isEnabled })
            return states.count == 1 ? states.first : nil
        }

        /// Opens Free Transform and drags from inside the box, leaving the transform open.
        func transform(by delta: CGPoint) {
            session.setActiveTool(.move)
            SelectionTools.beginFreeTransform(session)
            let tool = session.activeTool
            func event(_ p: CGPoint) -> ToolEvent { ToolEvent(location: p, modifiers: .control) }
            let box = ink?.cgRect ?? .zero, start = CGPoint(x: box.midX, y: box.midY)
            tool.mouseDown(event(start), session)
            tool.mouseDragged(event(CGPoint(x: start.x + delta.x, y: start.y + delta.y)), session)
            tool.mouseUp(event(CGPoint(x: start.x + delta.x, y: start.y + delta.y)), session)
            #expect(tool.hasPendingState)
        }

        var layer: Layer? { session.document.layer(id) }
        var shape: ShapeContent? { if case .shape(let s, _)? = layer?.content { s } else { nil } }
        /// The box of the outline as it is drawn.
        var outline: CGRect? { shape.map { ShapeRenderer.path(of: $0).boundingBoxOfPath } }
        var text: TextContent? { if case .text(let t, _)? = layer?.content { t } else { nil } }
        var ink: IntRect? { layer?.raster?.contentBounds() }
        /// The steps since the document opened.
        var steps: [String] { session.history.entries.dropFirst().map(\.name) }

        func describe(_ layer: Layer?) -> String {
            switch layer?.content {
            case .adjustment(let a)?: "\(a)"
            case .solidColor(let c)?: "\(c)"
            case .text(let t, _)?: "\(t)"
            case .shape(let s, _)?: "\(s)"
            default: ""
            }
        }
    }
}
