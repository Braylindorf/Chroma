import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Every control says what it does, or why it is disabled, when the pointer rests on it and to assistive apps.
@MainActor
@Suite(.serialized) struct ControlHelpTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func hueSaturationRangePickerAndReset(scheme: ColorScheme) throws {
        let initial = Adjustment.hueSaturation(try JSONDecoder().decode(HueSaturationParams.self, from: Data(#"""
            {"colorize":true,"hue":90,"lightness":0,"saturation":25,"ranges":{
              "reds":{"hue":30,"saturation":0,"lightness":0,"boundaries":[315,345,15,45]}
            }}
            """#.utf8)))
        let layer = Layer(name: "Hue/Saturation", content: .adjustment(initial))
        let session = EditorSession(document: Document(size: IntSize(width: 8, height: 8), layers: [layer]),
                                    name: "Hue/Saturation", app: AppModel())
        let editor = Hosted(PropertiesEditors.content(for: layer).environment(session).environment(session.app)
            .environment(\.colorScheme, scheme),
                            size: CGSize(width: 320, height: 390))
        defer { editor.close() }
        func current() -> Adjustment? {
            guard case .adjustment(let adjustment) = session.document.layer(layer.id)?.content else { return nil }
            return adjustment
        }

        let range = try #require(editor.controls.first { $0.label == "Hue range" })
        #expect(range.value == "Master")
        #expect(!range.isEnabled)
        #expect(range.help == "Turn off Colorize to edit a hue range.")

        let entries = session.history.entries.count
        try #require(editor.press("Reset"))
        #expect(current() == AdjustmentKind.hueSaturation.defaultValue)
        #expect(session.history.entries.count == entries + 1)
        #expect(editor.controls.first { $0.label == "Hue range" }?.isEnabled == true)
        session.undo()
        #expect(current() == initial)
        session.redo()
        #expect(current() == AdjustmentKind.hueSaturation.defaultValue)
    }

    @Test(arguments: [AdjustmentKind.hueSaturation, .brightnessContrast, .selectiveColor, .vibrance])
    func onlyLayersWithAnEarlierFormulaOfferToLeaveIt(_ kind: AdjustmentKind) throws {
        var vibrance = VibranceParams()
        vibrance.vibrance = 25
        var hue = HueSaturationParams(), ink = SelectiveColorParams()
        hue.lightness = 40
        ink.ranges[.reds] = SIMD4(20, 0, 0, 30)
        let current: Adjustment = switch kind {
        case .vibrance: .vibrance(vibrance)
        case .hueSaturation: .hueSaturation(hue)
        case .selectiveColor: .selectiveColor(ink)
        default: .brightnessContrast(.init(contrast: -40))
        }
        var earlier = current
        earlier.usesEarlierFormula = true
        for (initial, isOffered) in [(current, false), (earlier, true)] {
            let layer = Layer(name: initial.kind.displayName, content: .adjustment(initial))
            let session = EditorSession(document: Document(size: IntSize(width: 8, height: 8), layers: [layer]),
                                        name: "Formula", app: AppModel())
            let editor = Hosted(PropertiesEditors.content(for: layer).environment(session).environment(session.app),
                                size: CGSize(width: 320, height: 390))
            defer { editor.close() }
            func adjustment() -> Adjustment? {
                guard case .adjustment(let adjustment) = session.document.layer(layer.id)?.content else { return nil }
                return adjustment
            }
            let control = editor.controls.first { $0.label == "Use earlier formula" }
            #expect((control != nil) == isOffered)
            let reset = try #require(editor.controls.first { $0.label == "Reset" })
            #expect(reset.help.contains("Undo brings the earlier one back.") == isOffered)
            guard isOffered else { continue }
            #expect(control?.help.isEmpty == false)
            let entries = session.history.entries.count
            try #require(editor.press("Use earlier formula"))
            #expect(adjustment() == current)
            #expect(session.history.entries.count == entries + 1)
            session.undo()
            #expect(adjustment() == earlier)
            try #require(editor.press("Reset"))
            #expect(adjustment() == kind.defaultValue)
            session.undo()
            #expect(adjustment() == earlier)
        }
    }

    @Test func hueRangeSliderCommitsOneRangeEdit() async throws {
        var p = HueSaturationParams()
        p.hue = 18
        p[.reds].hue = 30
        let initial = Adjustment.hueSaturation(p)
        let layer = Layer(name: "Hue/Saturation", content: .adjustment(initial))
        let session = EditorSession(document: Document(size: IntSize(width: 8, height: 8), layers: [layer]),
                                    name: "Hue/Saturation", app: AppModel())
        let editor = Hosted(Drafting(source: initial) { value, commit in
            session.updateAdjustment(layer.id, value, commit: commit)
        } content: { value, commit in
            AdjustmentEditor(adjustment: value, onCommit: commit, hueRange: .reds)
        }, size: CGSize(width: 320, height: 390))
        defer { editor.close() }

        let picker = try #require(editor.controls.first { $0.label == "Hue range" })
        #expect(picker.isEnabled && picker.value == "Reds (edited)")
        #expect(editor.sliderValue("Hue") == "30")
        let entries = session.history.entries.count
        let first = editor.increment("Hue")
        try #require(first)
        let second = editor.increment("Hue")
        try #require(second)
        #expect(editor.sliderValue("Hue") == "32")
        #expect(session.history.entries.count == entries)

        _ = await eventually { session.history.entries.count != entries }
        try #require(session.history.entries.count == entries + 1)
        guard case .adjustment(.hueSaturation(let edited)) = session.document.layer(layer.id)?.content else {
            Issue.record("Missing Hue/Saturation layer")
            return
        }
        #expect(edited.hue == 18 && edited[.reds].hue == 32)
        session.undo()
        guard case .adjustment(let restored) = session.document.layer(layer.id)?.content else {
            Issue.record("Missing restored Hue/Saturation layer")
            return
        }
        #expect(restored == initial)
    }

    /// A tool's controls explain themselves whether or not the document lets them work.
    @Test(arguments: ToolID.allCases) func everyOptionHasHelp(_ tool: ToolID) throws {
        let session = try Self.session(tool)
        Hosted.withSharedOptionsBar(session) { bar in
            for control in bar.controls { #expect(!control.help.isEmpty, "\(tool.rawValue): \(control.label)") }
        }
    }

    @Test func anOptionSaysWhyItIsDisabledAndOtherwiseWhatItDoes() throws {
        for (mode, help) in [(ColorMode.rgb, "Show handles around selected layers"), (.cmyk, nil)] {
            let session = try Self.session(.move, mode)
            let bar = Hosted(OptionsBar().environment(session).environment(session.app), size: CGSize(width: 2400, height: 60))
            defer { bar.close() }
            let control = try #require(bar.controls.first { $0.label == "Show Transform Controls" })
            let expected = try #require(help ?? session.inkReason(.freeTransform))
            #expect(control.isEnabled == (mode == .rgb))
            #expect(control.help == expected)
            #expect(bar.tag(over: control) == expected)
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func nativeInkMoveEnablesSelectionAndAlignmentWhileTransformExplainsItsGate(scheme: ColorScheme) throws {
        let size = IntSize(width: 64, height: 48)
        var doc = Document(size: size, inkFormat: .cmyk16, profile: try .generic(), background: .black(.cmyk16))
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.locks = [] }
        let session = EditorSession(document: doc, name: "Ink Move", app: AppModel(),
                                    viewDefaults: TestDefaults.make("ink-move-controls"))
        session.setActiveTool(.move)
        session.options.selection.alignTo = .canvas
        let bar = Hosted(OptionsBar().environment(session).environment(session.app).environment(\.colorScheme, scheme),
                         size: CGSize(width: 2400, height: 60))
        defer { bar.close() }
        let controls = bar.controls
        for label in ["Auto-Select", "Auto-Select Target", "Align Left Edges"] {
            let control = try #require(controls.first { $0.label == label }, "\(label)")
            #expect(control.isEnabled)
            #expect(!control.help.isEmpty)
        }
        for label in ["Show Transform Controls", "Free Transform"] {
            let control = try #require(controls.first { $0.label == label })
            #expect(!control.isEnabled)
            #expect(control.help == session.inkReason(.freeTransform))
        }
    }

    @Test(arguments: [(ToolID.colorSampler, "Clear All", "There are no color samplers."), (.ruler, "Clear", "There is no ruler line."),
                      (.sliceSelect, "Delete", "Click a slice to select it.")])
    func clearingNothingSaysThereIsNothingToClear(_ tool: ToolID, _ label: String, _ reason: String) throws {
        let session = try Self.session(tool)
        let bar = Hosted(OptionsBar().environment(session).environment(session.app), size: CGSize(width: 2400, height: 60))
        defer { bar.close() }
        let control = try #require(bar.controls.first { $0.label == label })
        #expect(!control.isEnabled)
        #expect(bar.tag(over: control) == reason)
    }

    /// The palette's icons have no other name on screen than their help tag.
    @Test(arguments: [ColorMode.rgb, .cmyk]) func toolButtonsNameTheToolOrSayWhyItIsUnavailable(_ mode: ColorMode) throws {
        let session = try Self.session(.move, mode)
        let palette = Hosted(ToolPalette().environment(session).environment(session.app), size: CGSize(width: 60, height: 1400))
        defer { palette.close() }
        let buttons = palette.controls
        var checked: Set<Bool> = []
        for group in ToolPalette.clusters.flatMap({ $0 }) {
            let names = Dictionary(uniqueKeysWithValues: ToolID.tools(in: group).map { ($0.displayName, $0) })
            let button = try #require(buttons.first { names[$0.label] != nil }, "\(group)")
            let tool = try #require(names[button.label])
            let reason = session.observedToolUnavailableReason(tool)
            #expect(button.isEnabled == (reason == nil))
            let tag = palette.tag(over: button)
            if let reason {
                #expect(tag == reason, "\(tool.rawValue)")
                #expect(button.help == reason, "\(tool.rawValue)")
            } else {
                // The label already names the tool to assistive apps, so their help can say how to reach the others.
                #expect(tag.hasPrefix("\(tool.displayName) ("), "\(tool.rawValue)")
                #expect(!button.help.isEmpty, "\(tool.rawValue)")
            }
            checked.insert(reason == nil)
        }
        #expect(checked.contains(true) && (mode == .rgb || checked.contains(false)), "a mode with nothing to disable proves nothing")
    }

    /// The reason covers a control, or everything in a container, and gives way to their own help when it goes.
    @Test func aReasonReplacesHelpOnlyWhileItHolds() throws {
        let state = ReasonState()
        let host = Hosted(ReasonView(state: state), size: CGSize(width: 300, height: 200))
        defer { host.close() }
        func read(_ expected: [String: String]) {
            var controls = host.controls
            for _ in 0..<500 {
                if controls.allSatisfy({ expected[$0.label] == $0.help }) { break }
                host.settle()
                controls = host.controls
            }
            for (label, help) in expected {
                guard let control = controls.first(where: { $0.label == label }) else { Issue.record("no \(label)"); continue }
                #expect(control.help == help, "\(label)")
                #expect(host.tag(over: control) == help, "\(label)")
                #expect(control.isEnabled == (state.reason == nil), "\(label)")
            }
        }
        read(["Own": "Own help", "Inside": "Inside help", "Plain": ""])
        state.reason = "Not now."
        read(["Own": "Not now.", "Inside": "Not now.", "Plain": "Not now."])
        state.reason = nil
        read(["Own": "Own help", "Inside": "Inside help", "Plain": ""])
        // The controls are the same ones throughout, so focus, typing and open popovers survive.
        #expect(state.appearances == 1)
    }

    @Observable @MainActor final class ReasonState {
        var reason: String?
        var appearances = 0
    }

    private struct ReasonView: View {
        let state: ReasonState
        var body: some View {
            VStack {
                Button("Own") {}.help("Own help").onAppear { state.appearances += 1 }.disabled(because: state.reason)
                VStack { Button("Inside") {}.help("Inside help") }.disabled(because: state.reason)
                Button("Plain") {}.disabled(because: state.reason)
            }
        }
    }

    private static func session(_ tool: ToolID, _ mode: ColorMode = .rgb) throws -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let spec = NewDocumentSpec(size: IntSize(width: 64, height: 48), colorMode: mode)
        let session = mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        session.setActiveTool(tool)
        return session
    }
}

/// A view in an offscreen window, read as a person gets it: the tag the pointer brings up and the help assistive apps
/// read. SwiftUI builds its accessibility elements only once an assistive app asks for them.
@MainActor
private final class Hosted {
    struct Control { var label: String; var value: String; var help: String; var isEnabled: Bool; var frame: NSRect }

    private static var sharedOptionsBar: Hosted?
    private let window: NSWindow
    private let host: NSView
    private let slot: OptionsBarSlot?

    init(_ view: some View, size: CGSize) {
        _ = NSApplication.shared
        slot = nil
        host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        AssistiveClient.begin(self)
        settleHost(host, sleep: 0)
        settleView(settle) { tags != nil && accessibilityElements.contains(where: Self.isOperable) }
    }

    private init(reusableOptionsBar session: EditorSession) {
        _ = NSApplication.shared
        let size = CGSize(width: 2400, height: 60)
        let box = OptionsBarSlot(session)
        slot = box
        host = NSHostingView(rootView: SwappableOptionsBar(slot: box).frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
    }

    static func withSharedOptionsBar<R>(_ session: EditorSession, _ body: (Hosted) throws -> R) rethrows -> R {
        let token = NSObject()
        AssistiveClient.begin(token)
        let hosted: Hosted
        if let existing = sharedOptionsBar {
            hosted = existing
            hosted.slot?.session = session
        } else {
            hosted = Hosted(reusableOptionsBar: session)
            sharedOptionsBar = hosted
        }
        settleHost(hosted.host, sleep: 0)
        settleView(hosted.settle) {
            hosted.tags != nil
                && hosted.accessibilityElements.contains { Self.label($0) == session.activeToolID.displayName }
        }
        defer { AssistiveClient.end(token) }
        return try body(hosted)
    }

    func close() {
        AssistiveClient.end(self)
        window.close()
    }

    func settle() {
        settleHost(host)
    }

    private static let operable: Set<NSAccessibility.Role> = [.button, .checkBox, .popUpButton, .menuButton, .textField, .slider, .radioButton]

    var controls: [Control] {
        operableElements.map { node in
            Control(label: Self.label(node), value: Self.text(node, "accessibilityValue") ?? "",
                    help: Self.text(node, "accessibilityHelp") ?? "",
                    isEnabled: (node as AnyObject).isAccessibilityEnabled?() ?? false,
                    frame: (node as AnyObject).accessibilityFrame?() ?? .zero)
        }
    }

    func press(_ label: String) -> Bool {
        guard let node = accessibilityElements.first(where: { Self.isOperable($0) && Self.label($0) == label }),
              (node as AnyObject).accessibilityPerformPress?() == true else { return false }
        settle()
        return true
    }

    func sliderValue(_ label: String) -> String? {
        slider(label).flatMap { Self.text($0, "accessibilityValue") ?? Self.text($0, "accessibilityValueDescription") }
    }

    func increment(_ label: String) -> Bool {
        guard let slider = slider(label), (slider as AnyObject).accessibilityPerformIncrement?() == true else { return false }
        settle()
        return true
    }

    private func slider(_ label: String) -> NSObject? {
        // The number field beside a slider has the same name.
        accessibilityElements.first {
            Self.label($0) == label && Self.text($0, "accessibilityRole") != NSAccessibility.Role.textField.rawValue
                && $0.responds(to: NSSelectorFromString("accessibilityPerformIncrement"))
        }
    }

    private static func label(_ node: NSObject) -> String { AccessibilityTree.label(node) }
    private static func text(_ node: NSObject, _ name: String) -> String? { AccessibilityTree.text(node, name) }

    private static func isOperable(_ node: NSObject) -> Bool {
        text(node, "accessibilityRole").map { operable.contains(NSAccessibility.Role(rawValue: $0)) } ?? false
    }

    private var operableElements: [NSObject] { accessibilityElements.filter(Self.isOperable) }
    private var accessibilityElements: AccessibilityTree { AccessibilityTree(root: host) }

    private static let tagAtPoint = NSSelectorFromString("dynamicToolTipStringAtPoint:trackingRect:")

    /// What AppKit asks for the tag under the pointer. It joins the view with the tracking areas, after the first pass.
    private var tags: NSObject? {
        host.trackingAreas.lazy.compactMap { $0.owner as? NSObject }.first { $0.responds(to: Self.tagAtPoint) }
    }

    /// The help tag the pointer brings up near the middle of a control: its label and its box can have a gap between them.
    func tag(over control: Control) -> String {
        guard let tags else { Issue.record("SwiftUI gave the view no help tags to ask for"); return "" }
        typealias Read = @convention(c) (NSObject, Selector, CGPoint, UnsafeMutablePointer<CGRect>) -> NSString?
        let read = unsafeBitCast(tags.method(for: Self.tagAtPoint), to: Read.self)
        let frame = host.convert(window.convertFromScreen(control.frame), from: nil)
        var rect = CGRect.zero
        return [0, 4, 8].lazy.compactMap { read(tags, Self.tagAtPoint, CGPoint(x: frame.midX + $0, y: frame.midY), &rect) as String? }.first ?? ""
    }
}
