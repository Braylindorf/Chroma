import AppKit
import ChromaTools
@testable import ChromaUI
import SwiftUI

/// Swappable session container so a single offscreen window can host fresh `OptionsBar` instances per test.
@Observable @MainActor final class OptionsBarSlot {
    var session: EditorSession
    var generation: Int = 0
    init(_ session: EditorSession) { self.session = session }
}

struct SwappableOptionsBar: View {
    let slot: OptionsBarSlot
    var body: some View {
        OptionsBar()
            .id(slot.generation)
            .environment(slot.session)
            .environment(slot.session.app)
    }
}

/// An options bar in an offscreen window, read and operated through accessibility. SwiftUI builds its accessibility
/// elements only once an assistive app asks for them, which `assistive` stands in for while the bar is open.
@MainActor
final class Bar {
    private static var shared: Bar?
    let window: NSWindow
    private let host: NSView
    private let slot: OptionsBarSlot?

    init(_ session: EditorSession, scheme: ColorScheme? = nil) {
        _ = NSApplication.shared
        let size = CGSize(width: 2400, height: OptionMetrics.barHeight)
        slot = nil
        host = NSHostingView(rootView: OptionsBar().environment(session).environment(session.app)
            .frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let scheme { window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua) }
        window.contentView = host
        window.orderFrontRegardless()
        AssistiveClient.begin(self)
        settleHost(host, sleep: 0)
        settleView(settle) { hasLabels }
    }

    private init(reusable session: EditorSession) {
        _ = NSApplication.shared
        let size = CGSize(width: 2400, height: OptionMetrics.barHeight)
        let box = OptionsBarSlot(session)
        slot = box
        host = NSHostingView(rootView: SwappableOptionsBar(slot: box).frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
    }

    /// Reuses a single offscreen window while resetting `OptionsBar` state via `.id(generation)` and scoping
    /// `AssistiveClient` strictly to `body`.
    static func withShared<R>(_ session: EditorSession, _ body: (Bar) throws -> R) rethrows -> R {
        let token = NSObject()
        AssistiveClient.begin(token)
        let bar: Bar
        if let existing = shared {
            bar = existing
            bar.retarget(to: session)
        } else {
            bar = Bar(reusable: session)
            shared = bar
            settleHost(bar.host, sleep: 0)
            settleView(bar.settle) { bar.hasTool(session.activeToolID) }
        }
        defer {
            bar.closePopovers()
            AssistiveClient.end(token)
        }
        return try body(bar)
    }

    private func retarget(to session: EditorSession) {
        closePopovers()
        guard let slot else { return }
        slot.session = session
        settleHost(host, sleep: 0)
        settleView(settle) { hasTool(session.activeToolID) }
    }

    private func hasTool(_ tool: ToolID) -> Bool {
        element(tool.displayName) != nil
    }

    private func closePopovers() {
        guard let children = window.childWindows, !children.isEmpty else { return }
        for child in children {
            window.removeChildWindow(child)
            child.close()
        }
        // Reset popover `@State isPresented` when a shared bar hosted a popover, without rebuilding non-popover sweeps.
        if let slot { slot.generation &+= 1 }
        settleHost(host, sleep: 0)
    }

    /// The popover this bar has open. It closes with the bar.
    private init(popover: NSWindow, content: NSView) {
        window = popover
        host = content
        slot = nil
        settleHost(host, sleep: 0)
        settleView(settle) { hasLabels }
    }

    /// Presses a button that opens a popover.
    func openPopover(_ label: String) -> Bar? {
        // The views a popover hangs from join the window with the bar's fields, after its accessibility elements.
        let fields = elements.compactMap { ($0 as? NSCell)?.controlView }
        settleView(settle) { fields.allSatisfy { $0.window != nil } }
        guard press(label) else { return nil }
        settleHost(host, sleep: 0)
        settleView(settle, upTo: 500) { window.childWindows?.isEmpty == false }
        guard let panel = window.childWindows?.first, let content = panel.contentView else { return nil }
        return Bar(popover: panel, content: content)
    }

    func close() {
        AssistiveClient.end(self)
        window.close()
    }

    /// The height the bar asks for when nothing sets it, at the width of a small window.
    static func contentHeight(_ session: EditorSession) -> CGFloat {
        let free = NSHostingView(rootView: OptionsBar().environment(session).environment(session.app).frame(width: 600))
        return free.fittingSize.height
    }

    private func settle() {
        settleHost(host)
    }

    private var elements: AccessibilityTree { AccessibilityTree(root: host) }

    private static func attribute(_ element: NSObject, _ name: String) -> Any? {
        AccessibilityTree.attribute(element, name)
    }

    private static func label(_ element: NSObject) -> String? {
        for name in ["accessibilityLabel", "accessibilityTitle"] {
            if let text = attribute(element, name) as? String, !text.isEmpty { return text }
        }
        return nil
    }

    private func element(_ label: String) -> NSObject? { elements.first { Self.label($0) == label } }

    private var hasLabels: Bool { elements.contains { Self.label($0) != nil } }
    var labels: [String] { elements.compactMap(Self.label) }
    var values: [String] { elements.compactMap { Self.attribute($0, "accessibilityValue") as? String } }
    /// What a control's value reads as: its text, or the description of its number.
    func value(_ label: String) -> String? {
        element(label).flatMap { element in
            ["accessibilityValue", "accessibilityValueDescription"].lazy.compactMap { Self.attribute(element, $0) as? String }.first
        }
    }
    func value(_ label: String, settlingOn expected: String) -> String? {
        for _ in 0..<250 {
            let actual = value(label)
            if actual == expected { return actual }
            settle()
        }
        return value(label)
    }
    /// Nil when no control has this label.
    func isEnabled(_ label: String) -> Bool? { element(label)?.value(forKey: "accessibilityEnabled") as? Bool }

    func isEnabled(_ label: String, settlingOn expected: Bool) -> Bool? {
        for _ in 0..<250 {
            let actual = isEnabled(label)
            if actual == expected { return actual }
            settle()
        }
        return isEnabled(label)
    }
    func help(_ label: String) -> String? { element(label).flatMap { Self.attribute($0, "accessibilityHelp") as? String } }
    /// The buttons among `labels` shown as chosen.
    func selected(_ labels: [String]) -> [String] {
        labels.filter { element($0)?.value(forKey: "accessibilitySelected") as? Bool == true }
    }

    /// Presses a button, as an assistive app does. False when there is no such button.
    func press(_ label: String) -> Bool {
        guard let button = element(label), button.responds(to: NSSelectorFromString("accessibilityPerformPress")),
              button.value(forKey: "accessibilityPerformPress") as? Bool == true else { return false }
        settle()
        return true
    }

    /// Types into a numeric field and leaves it, as clicking elsewhere does. False when there is no such field.
    func type(_ text: String, into label: String) -> Bool {
        guard let field = (element(label) as? NSCell)?.controlView as? NSTextField else { return false }
        // The field joins the window in a later display pass than the one that builds its accessibility element.
        settleView(settle) { field.window != nil }
        guard window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { return false }
        settle()
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
        window.makeFirstResponder(nil)
        settle()
        return true
    }
}
