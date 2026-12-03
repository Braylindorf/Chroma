import AppKit
import SwiftUI
import Testing

/// A panel in an offscreen window, read and operated as an assistive app does it: by role, label, value, help and
/// enabled state.
@MainActor
final class HostedPanel {
    let window: NSWindow
    private(set) var host: NSView

    init(_ view: some View, size: CGSize) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        assistive(true)
        for _ in 0..<50 where elements.isEmpty { settle() }
    }

    func close() {
        assistive(false)
        window.close()
        // The view goes with its window, so it doesn't answer changes made for the next one.
        window.contentView = nil
        host = NSView()
    }

    /// SwiftUI builds its accessibility elements only once an assistive app asks for them.
    private func assistive(_ on: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on),
                                         with: "AXEnhancedUserInterface")
    }

    func settle() {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
    }

    /// Settles until the interface has caught up. A whole suite running at once can hold it up for seconds; after a
    /// wait that runs out, the rest are short and a broken panel still fails soon.
    func wait(until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        while !done() {
            guard Date() < deadline else { patience = 1; return done() }
            settle()
        }
        return true
    }
    private var patience: TimeInterval = 30

    struct Element {
        let node: NSObject
        var role: NSAccessibility.Role
        var label: String
        var value: String
        var help: String
        var isEnabled: Bool
        var frame: NSRect
    }

    var elements: [Element] {
        var found: [Element] = []
        func visit(_ item: Any, _ level: Int) {
            guard level < 40, let node = item as? NSObject else { return }
            if let role = Self.text(node, "accessibilityRole") {
                let label = ["accessibilityLabel", "accessibilityTitle"].compactMap { Self.text(node, $0) }.first { !$0.isEmpty } ?? ""
                found.append(Element(node: node, role: NSAccessibility.Role(rawValue: role), label: label,
                                     value: ["accessibilityValue", "accessibilityValueDescription"].compactMap { Self.text(node, $0) }.first { !$0.isEmpty } ?? "", help: Self.text(node, "accessibilityHelp") ?? "",
                                     isEnabled: (node as AnyObject).isAccessibilityEnabled?() ?? false,
                                     frame: (node as AnyObject).accessibilityFrame?() ?? .zero))
            }
            (Self.attribute(node, "accessibilityChildren") as? [Any])?.forEach { visit($0, level + 1) }
        }
        visit(host, 0)
        return found
    }

    func field(_ label: String) -> Element? { elements.first { $0.role == .textField && $0.label == label } }
    func button(_ label: String) -> Element? { elements.first { $0.role == .button && $0.label == label } }
    /// A control that steps: a slider, the square or a strip.
    func slider(_ label: String) -> Element? {
        elements.first { $0.role != .textField && $0.label == label && $0.node.responds(to: NSSelectorFromString("accessibilityPerformIncrement")) }
    }
    func shows(_ text: String) -> Bool { elements.contains { $0.role == .staticText && ($0.value == text || $0.label == text) } }

    /// What an element found earlier says at this moment.
    func value(of element: Element) -> String {
        ["accessibilityValue", "accessibilityValueDescription"].compactMap { Self.text(element.node, $0) }.first { !$0.isEmpty } ?? ""
    }

    private func perform(_ action: String, on element: Element?) -> Bool {
        guard let node = element?.node, node.responds(to: NSSelectorFromString(action)),
              node.value(forKey: action) as? Bool == true else { return false }
        settle()
        return true
    }
    func press(_ label: String) -> Bool { perform("accessibilityPerformPress", on: button(label)) }
    func step(_ label: String, up: Bool) -> Bool { step(slider(label), up: up) }
    func step(_ slider: Element?, up: Bool) -> Bool {
        perform(up ? "accessibilityPerformIncrement" : "accessibilityPerformDecrement", on: slider)
    }

    /// Clicks into a field, types over what it holds when there is something to type, and clicks away.
    func type(_ text: String?, into label: String) -> Bool {
        guard let element = field(label), let field = (element.node as? NSCell)?.controlView as? NSTextField else { return false }
        guard wait(until: { field.window != nil }), window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { return false }
        settle()
        if let text {
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            settle()
        }
        window.makeFirstResponder(nil)
        settle()
        return true
    }

    private static func attribute(_ node: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func text(_ node: NSObject, _ name: String) -> String? {
        let value = attribute(node, name)
        return value as? String ?? (value as? NSAttributedString)?.string
    }
}
