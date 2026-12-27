import AppKit
@testable import ChromaTestSupport
import Testing

@MainActor
struct AccessibilityTreeTests {
    private final class Node: NSObject {
        var children: [Node] = []
        var reads = 0

        @objc(accessibilityChildren) func readChildren() -> [Node] {
            reads += 1
            return children
        }
    }

    @Test func searchStopsBeforeReadingTheMatchOrItsSiblings() {
        let root = Node(), match = Node(), sibling = Node()
        root.children = [match, sibling]
        let found = AccessibilityTree(root: root).first { $0 === match }
        #expect(found === match)
        #expect(root.reads == 1)
        #expect(match.reads == 0 && sibling.reads == 0)
    }

    @Test func sharedChildrenAndBackEdgesAreVisitedOnceInReadingOrder() {
        let root = Node(), first = Node(), shared = Node(), last = Node()
        root.children = [first, shared, last]
        first.children = [shared]
        shared.children = [first]
        defer { shared.children = [] }
        let nodes = Array(AccessibilityTree(root: root))
        #expect(nodes == [root, first, shared, last])
        #expect(first.reads == 1 && shared.reads == 1)
    }

    @Test func settlingStopsOnReadinessOrAtTheTurnLimit() {
        var turns = 0, reads = 0
        settleView({ turns += 1 }) {
            reads += 1
            return turns == 2
        }
        #expect(turns == 2 && reads == 3)
        settleView({ turns += 1 }, upTo: 4) { false }
        #expect(turns == 6)
    }
}
