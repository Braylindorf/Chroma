import AppKit
import QuartzCore

/// The accessibility nodes under a view, each before its children, as an assistive app walks them. A search asks no
/// further than the node it was looking for: SwiftUI works out every attribute as it is read, so reading a whole
/// panel to find one button costs more than most of what the tests check.
@MainActor
struct AccessibilityTree: @MainActor Sequence {
    let root: NSObject

    struct Iterator: @MainActor IteratorProtocol {
        fileprivate var ahead: [(node: NSObject, level: Int)]
        fileprivate var last: (node: NSObject, level: Int)?
        // A child can appear under more than one parent. Keep the nodes alive so their identities stay unique.
        fileprivate var visited: [ObjectIdentifier: NSObject] = [:]

        @MainActor mutating func next() -> NSObject? {
            if let last, last.level < 39, let children = AccessibilityTree.attribute(last.node, "accessibilityChildren") as? [Any] {
                ahead.append(contentsOf: children.reversed().compactMap { ($0 as? NSObject).map { ($0, last.level + 1) } })
            }
            while let next = ahead.popLast() {
                let id = ObjectIdentifier(next.node)
                guard visited[id] == nil else { continue }
                visited[id] = next.node
                last = next
                return next.node
            }
            last = nil
            return nil
        }
    }

    func makeIterator() -> Iterator { Iterator(ahead: [(root, 0)]) }

    static func attribute(_ node: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
    }

    static func text(_ node: NSObject, _ name: String) -> String? {
        let value = attribute(node, name)
        return value as? String ?? (value as? NSAttributedString)?.string
    }

    /// The name an assistive app reads out, or nothing.
    static func label(_ node: NSObject) -> String {
        ["accessibilityLabel", "accessibilityTitle"].lazy.compactMap { text(node, $0) }.first { !$0.isEmpty } ?? ""
    }
}

/// Flushes layout and runs the main runloop briefly.
/// Pass `sleep: 0` to flush CoreAnimation and drain pending work without idling when already ready.
@MainActor func settleHost(_ host: NSView, sleep: TimeInterval = 0.004) {
    host.layoutSubtreeIfNeeded()
    if sleep <= 0 { CATransaction.flush() }
    let limit = sleep > 0 ? Date().addingTimeInterval(sleep) : Date.distantPast
    RunLoop.main.run(mode: .default, before: limit)
    host.layoutSubtreeIfNeeded()
}

/// Give the view up to `turns` layout passes. Stop querying SwiftUI as soon as the control is ready.
@MainActor func settleView(_ step: () -> Void, upTo turns: Int = 250, until ready: () -> Bool) {
    for _ in 0..<turns {
        if ready() { break }
        step()
    }
}
