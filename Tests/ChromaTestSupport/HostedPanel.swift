import AppKit
import SwiftUI
import Testing

/// A panel in an offscreen window, read and operated as an assistive app does it: by role, label, value, help and
/// enabled state.
@MainActor
final class HostedPanel {
    let window: NSWindow
    private(set) var host: NSView

    /// `hasKeyboard` makes the window act as the one in front, for tests that move the focus, type keys or click.
    init(_ view: some View, size: CGSize, hasKeyboard: Bool = false) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window = (hasKeyboard ? FrontWindow.self : NSWindow.self).init(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        if hasKeyboard { window.becomeKey() }
        AssistiveClient.begin(self)
        settleHost(host, sleep: 0)
        settleView(settle) { !elements.isEmpty }
    }

    /// Reads a window the app opened itself, such as a panel's sheet. Its owner closes it.
    init(reading window: NSWindow) {
        self.window = window
        host = window.contentView ?? NSView()
        settleHost(host, sleep: 0)
        settleView(settle) { !elements.isEmpty }
    }

    /// The popover this panel has open, once there is one. It closes with the panel.
    func popover() -> HostedPanel? {
        settleHost(host, sleep: 0)
        settleView(settle, upTo: 500) { window.childWindows?.isEmpty == false }
        guard let child = window.childWindows?.first, let content = child.contentView else { return nil }
        return HostedPanel(child, content)
    }
    private init(_ window: NSWindow, _ content: NSView) {
        self.window = window
        host = content
        settleHost(host, sleep: 0)
        settleView(settle) { !elements.isEmpty }
    }
    func closePopover() {
        for child in window.childWindows ?? [] {
            window.removeChildWindow(child)
            child.close()
        }
        settleHost(host, sleep: 0)
        settleView(settle) { window.childWindows?.isEmpty ?? true }
    }

    /// The test process is never the active app, so its windows never become key on their own.
    private final class FrontWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    func close() {
        AssistiveClient.end(self)
        window.close()
        // The view goes with its window, so it doesn't answer changes made for the next one.
        window.contentView = nil
        host = NSView()
    }

    func settle() {
        settleHost(host)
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
        /// A checkbox's or switch's state, which it holds as a number. Nil for anything else.
        @MainActor var isChecked: Bool? { (HostedPanel.attribute(node, "accessibilityValue") as? NSNumber)?.boolValue }
    }

    /// Every element, read as it is reached.
    struct Elements: @MainActor Sequence, @MainActor CustomStringConvertible {
        fileprivate let tree: AccessibilityTree

        struct Iterator: @MainActor IteratorProtocol {
            fileprivate var nodes: AccessibilityTree.Iterator

            @MainActor mutating func next() -> Element? {
                while let node = nodes.next() {
                    if let element = HostedPanel.element(node) { return element }
                }
                return nil
            }
        }
        @MainActor func makeIterator() -> Iterator { Iterator(nodes: tree.makeIterator()) }
        @MainActor var isEmpty: Bool { !tree.contains { HostedPanel.role($0) != nil } }
        @MainActor var description: String { "\(Array(self))" }
    }
    var elements: Elements { Elements(tree: AccessibilityTree(root: host)) }

    /// The first element with this name that `matches`. Only that one is read in full.
    private func element(named label: String, where matches: (NSObject, NSAccessibility.Role) -> Bool) -> Element? {
        AccessibilityTree(root: host).first { node in
            guard let role = Self.role(node) else { return false }
            return matches(node, role) && AccessibilityTree.label(node) == label
        }.flatMap(Self.element)
    }

    private static func role(_ node: NSObject) -> NSAccessibility.Role? {
        text(node, "accessibilityRole").map(NSAccessibility.Role.init(rawValue:))
    }

    private static func element(_ node: NSObject) -> Element? {
        guard let role = role(node) else { return nil }
        return Element(node: node, role: role, label: AccessibilityTree.label(node), value: value(node),
                       help: text(node, "accessibilityHelp") ?? "", isEnabled: (node as AnyObject).isAccessibilityEnabled?() ?? false,
                       frame: (node as AnyObject).accessibilityFrame?() ?? .zero)
    }

    /// What an assistive app finds the keyboard in. `elements` has no rows of an AppKit table, so it misses a field there.
    var focused: Element? { (window.accessibilityFocusedUIElement as? NSObject).flatMap(Self.element) }

    func field(_ label: String) -> Element? { element(named: label) { $1 == .textField } }
    func button(_ label: String) -> Element? { element(named: label) { $1 == .button } }
    /// A control that steps: a slider, the square or a strip.
    func slider(_ label: String) -> Element? {
        element(named: label) { $1 != .textField && $0.responds(to: NSSelectorFromString("accessibilityPerformIncrement")) }
    }
    func shows(_ text: String) -> Bool {
        AccessibilityTree(root: host).contains {
            Self.role($0) == .staticText && (Self.value($0) == text || AccessibilityTree.label($0) == text)
        }
    }

    /// What an element found earlier says at this moment.
    func value(of element: Element) -> String { Self.value(element.node) }
    private static func value(_ node: NSObject) -> String {
        ["accessibilityValue", "accessibilityValueDescription"].lazy.compactMap { text(node, $0) }.first { !$0.isEmpty } ?? ""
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

    /// An action VoiceOver offers for an element beside its press.
    func perform(_ action: String, on label: String) -> Bool {
        guard let node = button(label)?.node,
              let custom = (Self.attribute(node, "accessibilityCustomActions") as? [NSAccessibilityCustomAction])?.first(where: { $0.name == action })
        else { return false }
        let done = custom.handler?() ?? (custom.target.map { _ = $0.perform(custom.selector, with: custom); return true } ?? false)
        settle()
        return done
    }

    private func mouse(_ type: NSEvent.EventType, _ element: Element, count: Int) -> NSEvent? {
        mouse(type, at: NSPoint(x: element.frame.midX, y: element.frame.midY), count: count)
    }
    private func mouse(_ type: NSEvent.EventType, at screen: NSPoint, count: Int) -> NSEvent? {
        let point = window.convertPoint(fromScreen: screen)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)
    }

    /// Only for a panel that `hasKeyboard`: any other window holds its first press back for later. Without `settling`, no
    /// timer the last press starts can have fired yet, however slow the machine is. Returns the seconds the presses took, or nil
    /// when there is no such button.
    @discardableResult func click(_ label: String, count: Int, settling: Bool = true) -> TimeInterval? {
        guard let element = button(label) else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        for n in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { mouse(type, element, count: n).map(window.sendEvent) }
        }
        let seconds = ProcessInfo.processInfo.systemUptime - start
        if settling { settle() }
        return seconds
    }

    /// A click at a point on the screen, where a panel has nothing to name.
    func click(at screen: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { mouse(type, at: screen, count: 1).map(window.sendEvent) }
        settle()
    }

    /// The parts of a click or drag at points on the screen, for what happens before it ends.
    func press(at screen: NSPoint) { send(.leftMouseDown, at: screen) }
    func move(to screen: NSPoint) { send(.leftMouseDragged, at: screen) }
    func release(at screen: NSPoint) { send(.leftMouseUp, at: screen) }
    private func send(_ type: NSEvent.EventType, at screen: NSPoint) {
        mouse(type, at: screen, count: 1).map(window.sendEvent)
        settle()
    }

    /// Drags between two points of the content, measured from its top left corner.
    func drag(from start: CGPoint, to end: CGPoint, settling: Bool = true) {
        drag(through: [start, CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), end], settling: settling)
    }

    /// Presses at the first point, moves through the others and lets go at the last.
    func drag(through points: [CGPoint], settling: Bool = true) {
        guard let start = points.first, let end = points.last else { return }
        func screen(_ p: CGPoint) -> NSPoint {
            window.convertPoint(toScreen: host.convert(NSPoint(x: p.x, y: host.isFlipped ? p.y : host.bounds.height - p.y), to: nil))
        }
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start)] + points.dropFirst().map { (.leftMouseDragged, $0) } + [(.leftMouseUp, end)] {
            mouse(type, at: screen(point), count: 1).map(window.sendEvent)
            if settling { settle() }
        }
    }

    /// The menu a right-click on a row opens, without showing it.
    func menu(of label: String) -> NSMenu? {
        guard let element = button(label), let event = mouse(.rightMouseDown, element, count: 1) else { return nil }
        var view = host.hitTest(host.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        while let v = view {
            if let menu = v.menu(for: event) {
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
                return menu
            }
            view = v.superview
        }
        return nil
    }
    func choose(_ title: String, in menu: NSMenu) {
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        settle()
    }

    /// Tabs through the window until the keyboard is in the list that has a row named `label`.
    func focusList(of label: String) -> Bool {
        window.makeFirstResponder(nil)
        for _ in 0..<30 {
            window.selectNextKeyView(nil)
            settle()
            guard let view = window.firstResponder as? NSView, view !== host, let row = button(label)?.frame else { continue }
            if window.convertToScreen(view.convert(view.bounds, to: nil)).contains(NSPoint(x: row.midX, y: row.midY)) { return true }
        }
        return false
    }

    enum Key { case upArrow, downArrow, space, `return`, delete, escape }
    /// `throughApp` lets the app's event monitors see the key first. The canvas takes its keys there.
    func key(_ key: Key, throughApp: Bool = false) {
        let (code, characters): (UInt16, String) = switch key {
        case .upArrow: (126, "\u{F700}")
        case .downArrow: (125, "\u{F701}")
        case .space: (49, " ")
        case .return: (36, "\r")
        case .delete: (51, "\u{7F}")
        case .escape: (53, "\u{1B}")
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code).map(throughApp ? NSApp.sendEvent : window.sendEvent)
        }
        settle()
    }

    /// Clicks into a field, types over what it holds when there is something to type, and clicks away unless it is to
    /// stay unfinished.
    func type(_ text: String?, into label: String, leaving: Bool = true) -> Bool {
        guard let element = field(label), let field = (element.node as? NSCell)?.controlView as? NSTextField else { return false }
        guard wait(until: { field.window != nil }), window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { return false }
        settle()
        if let text {
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            settle()
        }
        guard leaving else { return true }
        window.makeFirstResponder(nil)
        settle()
        return true
    }

    private static func attribute(_ node: NSObject, _ name: String) -> Any? { AccessibilityTree.attribute(node, name) }
    private static func text(_ node: NSObject, _ name: String) -> String? { AccessibilityTree.text(node, name) }
}
