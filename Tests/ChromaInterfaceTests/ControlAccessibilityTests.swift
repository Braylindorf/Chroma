import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// What VoiceOver gets from controls whose picture says the rest: names, values, help, reasons and stepping.
@MainActor
@Suite(.serialized) struct ControlAccessibilityTests {
    private static let menus: Set<NSAccessibility.Role> = [.popUpButton, .menuButton]
    private static let operable = menus.union([.button, .checkBox, .textField, .slider, .radioButton, .incrementor])

    private static func session(_ tool: ToolID = .move, _ mode: ColorMode = .rgb) throws -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let spec = NewDocumentSpec(size: IntSize(width: 64, height: 48), colorMode: mode)
        let session = mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        session.setActiveTool(tool)
        return session
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private static func host(_ view: some View, _ session: EditorSession, _ scheme: ColorScheme = .light,
                             size: CGSize = CGSize(width: 340, height: 420)) -> HostedPanel {
        HostedPanel(view.environment(session).environment(session.app).environment(\.colorScheme, scheme), size: size)
    }

    // MARK: Rename fields

    @Test func theLayerRenameFieldIsNamed() throws {
        let session = try Self.session()
        let panel = Self.host(LayersPanel(), session)
        defer { panel.close() }
        let name = try #require(session.document.activeLayer?.name)
        #expect(panel.wait { Self.find(LayersTableView.self, in: panel.host)?.numberOfRows ?? 0 > 0 })
        let list = try #require(Self.find(LayersTableView.self, in: panel.host)?.controller)
        list.beginRename(try #require(session.document.activeLayerID))
        #expect(panel.wait { panel.focused?.role == .textField })
        #expect(panel.focused?.value == name, "the field shows the name")
        #expect(panel.focused?.label == "Layer name")
    }

    @Test func thePathRenameFieldIsNamed() throws {
        let session = try Self.session()
        session.newPath()
        let panel = Self.host(PathsPanel(), session)
        defer { panel.close() }
        let path = try #require(session.document.paths.first)
        #expect(panel.wait { Self.find(PathsTableView.self, in: panel.host)?.numberOfRows ?? 0 > 0 })
        let list = try #require(Self.find(PathsTableView.self, in: panel.host)?.controller)
        list.beginRename(path.id)
        #expect(panel.wait { panel.focused?.role == .textField })
        #expect(panel.focused?.value == path.name, "the field shows the name")
        #expect(panel.focused?.label == "Path name")
    }

    // MARK: Number fields and the blend menu

    @Test func theLayersPanelNamesItsNumberFields() throws {
        let session = try Self.session()
        let panel = Self.host(LayersPanel(), session)
        defer { panel.close() }
        #expect(panel.wait { panel.elements.contains { $0.role == .textField } })
        let fields = panel.elements.filter { $0.role == .textField }
        #expect(Set(["Opacity", "Fill"]).isSubset(of: fields.map(\.label)), "\(fields.map { "\($0.label) \($0.value)" })")
    }

    @Test func thePropertiesPanelNamesItsNumberFieldsAndSaysWhyOneIsOff() throws {
        let session = try Self.session()
        let panel = Self.host(PropertiesPanel(), session, size: CGSize(width: 340, height: 900))
        defer { panel.close() }
        #expect(panel.wait { panel.elements.contains { $0.role == .textField } })
        let fields = panel.elements.filter { $0.role == .textField }
        #expect(!fields.isEmpty && fields.allSatisfy { !$0.label.isEmpty }, "\(fields.map { "\($0.label) \($0.value)" })")
        #expect(fields.allSatisfy { $0.isEnabled || !$0.help.isEmpty }, "\(fields.map { "\($0.label): \($0.help)" })")
    }

    @Test func theBlendMenuSaysItsNameOnce() throws {
        let session = try Self.session()
        let panel = Self.host(PatternsPanel(), session)
        defer { panel.close() }
        let menus = panel.elements.filter { Self.menus.contains($0.role) }
        #expect(menus.contains { $0.label == "Blend mode" }, "\(menus.map(\.label))")
    }

    // MARK: Panel menus

    @Test(arguments: [ColorScheme.light, .dark]) func thePanelsActionMenusAreNamed(_ scheme: ColorScheme) throws {
        let session = try Self.session()
        let cases: [(AnyView, String)] = [(AnyView(GradientsPanel()), "Gradient preset actions"), (AnyView(PatternsPanel()), "Pattern actions"),
                                          (AnyView(SwatchesPanel()), "Swatch actions"), (AnyView(PathsPanel()), "Paths panel menu")]
        for (view, name) in cases {
            let panel = Self.host(view, session, scheme)
            defer { panel.close() }
            let menus = panel.elements.filter { Self.menus.contains($0.role) }
            #expect(menus.contains { $0.label == name && $0.help == name }, "\(name): \(menus.map { "\($0.label) (\($0.help))" })")
        }
    }

    /// Each greyed-out item keeps the reason it is off, also in a menu whose button has a help tag of its own.
    @Test func menuItemsThatAreOffSayWhy() throws {
        func disabled(_ menu: NSMenu) -> [NSMenuItem] {
            menu.update()
            return menu.items.flatMap { item in item.submenu.map(disabled) ?? (item.isEnabled || item.isSeparatorItem ? [] : [item]) }
        }
        func check(_ view: some View, _ session: EditorSession, _ titles: [String], _ location: SourceLocation = #_sourceLocation) {
            let menu = NSHostingMenu(rootView: view.environment(session).environment(session.app))
            let off = disabled(menu)
            for title in titles {
                let item = off.first { $0.title == title }
                #expect(item != nil, "\(title) isn't off: \(off.map(\.title))", sourceLocation: location)
                #expect(item?.toolTip?.isEmpty == false, "\(title) doesn't say why it is off", sourceLocation: location)
            }
        }
        let empty = try Self.session()
        empty.document.setActiveLayer(nil)
        empty.commit("Select Nothing")
        check(SwatchesPanel(), empty, ["Restore Defaults"])
        check(PathsPanel(), empty, ["Delete Path", "Make Selection…", "Stroke Path…"])
        check(PatternsPanel(), empty, ["Define Pattern…"])
        let converting = try Self.session()
        converting.isConvertingMode = true
        check(StatusBar(), converting, ["Assign Profile…", "Convert to Profile…"])
        let settings = ColorSettings(defaults: TestDefaults.make("menu-reasons"))
        settings.setProfileID("press.fogra39", for: .cmyk)
        converting.app.profileLibrary = ProfileLibrary(settings: settings, files: [])
        check(ColorModeMenu(), converting, [ColorPanelMode.cmyk.title])
        check(ItemActionsButton(name: "Photo", visible: true) { Button("Show in Finder") {}.disabledMenuItem(because: "It's gone.") }, empty, ["Show in Finder"])
    }

    // MARK: Angle dial

    @Observable @MainActor final class Light {
        var angle = 30.0
        var altitude = 45.0
        var reason: String?
    }

    private struct Dial: View {
        @Bindable var light: Light
        var hasAltitude: Bool
        var body: some View {
            LightDial(angle: $light.angle, altitude: hasAltitude ? $light.altitude : nil).disabled(because: light.reason)
        }
    }

    @Test(arguments: [false, true]) func theDialSaysItsAngleAndSteps(hasAltitude: Bool) throws {
        let light = Light()
        let panel = HostedPanel(Dial(light: light, hasAltitude: hasAltitude), size: CGSize(width: 80, height: 80))
        defer { panel.close() }
        func value(_ angle: Int) -> String { "\(angle) degrees" + (hasAltitude ? ", altitude 45 degrees" : "") }
        let dial = try #require(panel.elements.first { $0.label == "Angle" }, "\(panel.elements)")
        #expect(dial.value == value(30))
        #expect(dial.help.hasPrefix("Drag to aim"), "\(dial.help)")
        #expect(dial.isEnabled)
        #expect(panel.step("Angle", up: true))
        #expect(light.angle == 31)
        #expect(panel.wait { panel.slider("Angle")?.value == value(31) })
        light.angle = 180
        #expect(panel.wait { panel.slider("Angle")?.value == value(180) })
        #expect(panel.step("Angle", up: true) && light.angle == -179, "it goes around: \(light.angle)")
        #expect(panel.step("Angle", up: false) && light.angle == 180, "\(light.angle)")

        light.reason = "Not now."
        #expect(panel.wait { panel.elements.first { $0.label == "Angle" }?.isEnabled == false })
        #expect(panel.elements.first { $0.label == "Angle" }?.help == "Not now.")
        _ = panel.step("Angle", up: true)
        #expect(light.angle == 180, "a disabled dial doesn't turn")
    }

    // MARK: Options bar menus

    private static func bar(_ session: EditorSession, _ scheme: ColorScheme = .light) -> HostedPanel {
        host(OptionsBar(), session, scheme, size: CGSize(width: 2400, height: 60))
    }

    @Test(arguments: [ColorScheme.light, .dark]) func theArtboardMenusAreNamedWithoutShowingIt(_ scheme: ColorScheme) throws {
        let session = try Self.session(.artboard)
        let bar = Self.bar(session, scheme)
        defer { bar.close() }
        let menus = bar.elements.filter { Self.menus.contains($0.role) }
        #expect(bar.shows("Size"))
        for (name, shown) in [("Orientation", "Landscape"), ("Background", "White")] {
            let menu = menus.first { $0.label == name }
            #expect(menu?.value == shown, "\(name): \(menus.map { "\($0.label) = \($0.value)" })")
            #expect(menu?.help.isEmpty == false && !bar.shows(name))
        }
    }

    private static var sharedOptionsBar: (window: NSWindow, host: NSView, slot: OptionsBarSlot)?

    @Test(arguments: ToolID.allCases) func everyOptionIsNamed(_ tool: ToolID) throws {
        let session = try Self.session(tool)
        session.options.vector.strokeEnabled = true
        let token = NSObject()
        AssistiveClient.begin(token)
        defer { AssistiveClient.end(token) }
        let host: NSView
        if let existing = Self.sharedOptionsBar {
            existing.slot.session = session
            host = existing.host
        } else {
            _ = NSApplication.shared
            let size = CGSize(width: 2400, height: 60)
            let slot = OptionsBarSlot(session)
            let view = NSHostingView(rootView: SwappableOptionsBar(slot: slot).environment(\.colorScheme, .light)
                .frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFrontRegardless()
            Self.sharedOptionsBar = (window, view, slot)
            host = view
        }
        settleHost(host, sleep: 0)
        settleView({ settleHost(host) }) {
            AccessibilityTree(root: host).contains { AccessibilityTree.label($0) == tool.displayName }
        }
        for node in AccessibilityTree(root: host) {
            guard let rawRole = AccessibilityTree.text(node, "accessibilityRole") else { continue }
            let role = NSAccessibility.Role(rawValue: rawRole)
            guard Self.operable.contains(role) else { continue }
            let label = AccessibilityTree.label(node)
            if label.isEmpty {
                let value = ["accessibilityValue", "accessibilityValueDescription"].lazy.compactMap { AccessibilityTree.text(node, $0) }.first { !$0.isEmpty } ?? ""
                let help = AccessibilityTree.text(node, "accessibilityHelp") ?? ""
                Issue.record("\(tool.rawValue): \(role.rawValue) showing \(value), \(help)")
            }
        }
    }

    // MARK: Segmented control

    @Observable @MainActor final class Choice {
        var value = 0
        var inner: String?
        var outer: String?
    }

    private struct Segments: View {
        @Bindable var choice: Choice
        var body: some View {
            VStack {
                ChromaSegmented("Align", selection: $choice.value, options: [(0, "Left"), (1, "Center")])
                    .help("Where the lines start")
                    .disabled(because: choice.inner)
                ChromaSegmented("Plain", selection: $choice.value, options: [(0, "First"), (1, "Second")])
            }
            .disabled(because: choice.outer)
        }
    }

    @Test(arguments: [ColorScheme.light, .dark]) func eachSegmentSaysWhatItDoesOrWhyItCant(_ scheme: ColorScheme) throws {
        let choice = Choice()
        let panel = HostedPanel(Segments(choice: choice).environment(\.colorScheme, scheme), size: CGSize(width: 300, height: 120))
        defer { panel.close() }
        func expect(_ labels: [String], _ help: String, enabled: Bool) {
            for label in labels {
                _ = panel.wait { panel.button(label)?.help == help && panel.button(label)?.isEnabled == enabled }
                let segment = panel.button(label)
                #expect(segment?.help == help && segment?.isEnabled == enabled, "\(label): \(segment?.help ?? "nil")")
            }
        }
        let align = ["Left", "Center"], plain = ["First", "Second"]
        expect(align, "Where the lines start", enabled: true)
        expect(plain, "Choose the plain", enabled: true)
        #expect(panel.press("Center") && choice.value == 1)

        choice.inner = "Lines are centered."
        expect(align, "Lines are centered.", enabled: false)
        expect(plain, "Choose the plain", enabled: true)
        _ = panel.press("Left")
        #expect(choice.value == 1)
        // The reason on screen is the outer one's.
        choice.outer = "Nothing to align."
        expect(align + plain, "Nothing to align.", enabled: false)
        choice.inner = nil
        choice.outer = nil
        expect(align, "Where the lines start", enabled: true)
    }
}
