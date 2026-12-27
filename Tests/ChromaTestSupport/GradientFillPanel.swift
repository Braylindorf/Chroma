import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// A session with the real Layers panel and Properties in front of it, used as an assistive app and a mouse do, and the
/// composite its canvas shows. The settings of the active Gradient Fill layer are read from the document. `PatternFillPanel.swift`
/// adds what a Pattern Fill layer needs.
@MainActor final class GradientFillPanel {
    nonisolated static let modes: [(ColorMode, BitDepth)] = [(.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight),
                                                             (.grayscale, .sixteen), (.grayscale, .thirtyTwo), (.lab, .eight),
                                                             (.lab, .sixteen), (.bitmap, .one)]
    static let red = RGBA(r: 0.8, g: 0.1, b: 0.2), blue = RGBA(r: 0.1, g: 0.3, b: 0.9)

    let session: EditorSession
    let app: AppModel
    let prefs = CanvasPreferences(defaults: TestDefaults.make("gradient-fill-panel"))
    private let controller: PropertiesController
    private(set) var properties: HostedPanel!

    /// One white layer, below whatever the test adds.
    static func document(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, size: IntSize = IntSize(width: 60, height: 40)) -> ChromaCore.Document {
        var d = Document(size: size, background: .white)
        if mode != .rgb || depth != .eight { d.convertColorMode(to: mode, depth: depth) }
        return d
    }

    /// `saved` are the person's own presets, as the Gradients panel keeps them. `editorOnly` leaves out the panel around the
    /// layer's settings: controls inside it don't say where they are, and a drag has to know.
    init(_ document: ChromaCore.Document, saved: [ColorGradient] = [], editorOnly: Bool = false, hasKeyboard: Bool = false, width: CGFloat = 300) {
        let defaults = TestDefaults.make("gradient-fill-app")
        if !saved.isEmpty {
            let store = GradientPresetStore(defaults: defaults)
            for gradient in saved { store.add(gradient) }
        }
        app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.patternStore = PatternPresetStore(defaults: defaults)
        session = EditorSession(document: document, name: "Gradient Fill", app: app, viewDefaults: TestDefaults.make("gradient-fill-view"))
        controller = PropertiesController(session: session, app: app, prefs: prefs)
        let size = CGSize(width: width, height: 1100)
        if editorOnly {
            let editor = KindEditor(model: session.layerRows).environment(session).environment(app).environment(prefs)
            properties = HostedPanel(editor.padding(Theme.space3).frame(maxHeight: .infinity, alignment: .top), size: size, hasKeyboard: true)
        } else {
            properties = HostedPanel(Host(controller: controller), size: size, hasKeyboard: hasKeyboard)
        }
    }

    /// A document that already holds the fill, shown by Properties.
    convenience init(_ fill: GradientFill, _ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, saved: [ColorGradient] = [], editorOnly: Bool = false, hasKeyboard: Bool = false,
                     change: (inout Layer) -> Void = { _ in }) throws {
        var d = Self.document(mode, depth), layer = Layer(name: "Gradient", content: .gradientFill(fill.mappingColors(d.constrainInterfaceColor)))
        change(&layer)
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        self.init(d, saved: saved, editorOnly: editorOnly, hasKeyboard: hasKeyboard)
        // Without an editor there is nothing to wait for.
        let shown = hasEditor && properties.wait { self.properties.field("Scale") != nil }
        if !shown { close() }
        try #require(shown, "Properties shows no settings for a Gradient Fill layer")
    }

    private struct Host: NSViewRepresentable {
        let controller: PropertiesController
        func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
        func updateNSView(_ view: PropertiesPanelView, context: Context) {}
    }

    private var hasEditor: Bool { if case .editor = controller.makeState().body { true } else { false } }

    func close() { properties.close() }

    // MARK: Document

    var id: LayerID { session.document.activeLayerID ?? LayerID() }
    var fill: GradientFill? { if case .gradientFill(let f)? = session.document.activeLayer?.content { f } else { nil } }
    /// The steps since the document opened.
    var steps: [String] { session.history.entries.prefix(session.history.currentIndex + 1).dropFirst().map(\.name) }

    /// Every pixel the canvas shows.
    func canvas() throws -> [SIMD4<Float>] { try session.compositor.samplePrecise(session.document, in: session.document.bounds).colors }
    func pixel(_ x: Int, _ y: Int) throws -> SIMD4<Float> { try canvas()[y * session.document.size.width + x] }

    // MARK: Properties

    private static let menus: Set<NSAccessibility.Role> = [.popUpButton, .menuButton]
    static let toggles = ["Reverse", "Dither", "Align with layer"]
    func menu(_ name: String) -> HostedPanel.Element? { properties.elements.first { Self.menus.contains($0.role) && $0.label == name } }
    func toggle(_ name: String) -> HostedPanel.Element? { properties.elements.first { $0.label == name && $0.isChecked != nil } ?? properties.elements.first { $0.label == name && ["On", "Off"].contains($0.value) } }
    func text(_ field: String) -> String? { properties.field(field).map { $0.value.trimmingCharacters(in: .whitespaces) } }

    func press(_ toggle: String) -> Bool {
        guard let node = self.toggle(toggle)?.node, node.responds(to: NSSelectorFromString("accessibilityPerformPress")) else { return false }
        _ = (node as AnyObject).accessibilityPerformPress?()
        for _ in 0..<3 { properties.settle() }
        return true
    }

    /// Chooses an item of a menu in Properties. The menu is built from the same views without showing it.
    func choose(_ title: String, from name: String) -> Bool {
        guard let layer = session.document.activeLayer, menu(name)?.isEnabled == true else { return false }
        let root = NSHostingMenu(rootView: PropertiesEditors.content(for: layer).environment(session).environment(app).environment(prefs)
            .environment(\.documentColors, session.layerRows.document.profile.interface.stored))
        return Self.choose(title, from: name, in: root) { self.properties.settle() }
    }

    /// The same for the menus in the Layers panel's footer.
    func chooseInFooter(_ title: String) -> Bool {
        let root = NSHostingMenu(rootView: LayersPanel().environment(session).environment(app))
        root.update()
        guard let menu = root.items.compactMap(\.submenu).first(where: { m in m.update(); return m.indexOfItem(withTitle: "Solid Color") >= 0 }),
              case let index = menu.indexOfItem(withTitle: title), index >= 0, menu.items[index].isEnabled else { return false }
        menu.performActionForItem(at: index)
        for _ in 0..<3 { properties.settle() }
        return true
    }

    private static func choose(_ title: String, from name: String, in root: NSMenu, settle: () -> Void) -> Bool {
        root.update()
        guard let choices = root.items.first(where: { $0.submenu != nil && ($0.title == name || $0.toolTip == name) })?.submenu else { return false }
        choices.update()
        let index = choices.indexOfItem(withTitle: title)
        guard index >= 0, choices.items[index].isEnabled else { return false }
        choices.performActionForItem(at: index)
        for _ in 0..<3 { settle() }
        return true
    }

    // MARK: Mouse

    /// Suites take turns on the main actor, and SwiftUI follows one mouse: a second drag waits for the first.
    private static var isDragging = false

    /// Drags in the panel's window through `points` (screen coordinates). SwiftUI takes an event in its own time, so each
    /// move waits for the layer to change, except those `still` names, and then calls `during`.
    func drag(_ points: [NSPoint], still: Set<Int> = [], during: (Int) throws -> Void = { _ in }) async throws {
        func send(_ type: NSEvent.EventType, _ p: NSPoint) async throws {
            let event = NSEvent.mouseEvent(with: type, location: properties.window.convertPoint(fromScreen: p), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: properties.window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            properties.window.sendEvent(try #require(event))
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(10))
                properties.settle()
            }
        }
        while Self.isDragging { try await Task.sleep(for: .milliseconds(5)) }
        Self.isDragging = true
        defer { Self.isDragging = false }
        let count = steps.count
        try await send(.leftMouseDown, try #require(points.first))
        for (i, p) in points.enumerated().dropFirst() {
            let before = fill, pattern = patternFill
            try await send(.leftMouseDragged, p)
            if !still.contains(i) {
                let moved = await eventually(within: 10, step: { self.properties.settle() }) { self.fill != before || self.patternFill != pattern }
                #expect(moved, "move \(i) changes the fill")
            }
            try during(i)
        }
        try await send(.leftMouseUp, try #require(points.last))
        _ = await eventually(within: 2, step: { self.properties.settle() }) { self.steps.count > count }
    }
}
