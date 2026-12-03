import ChromaCore
import Testing

/// Changing how many steps a document keeps, with the current state anywhere in the list.
struct HistoryLimitTests {
    /// "Open" and then `steps` edits; each document is as wide as its step number plus one.
    private func history(steps: Int, limit: Int = 60) -> History {
        var h = History(initial: document(0), limit: limit)
        for i in stride(from: 1, through: steps, by: 1) { h.record("Step \(i)", document(i)) }
        return h
    }
    private func document(_ step: Int) -> Document { Document(size: IntSize(width: step + 1, height: 1)) }
    private func step(_ document: Document?) -> Int? { document.map { $0.size.width - 1 } }
    private func steps(_ h: History) -> [Int] { h.entries.map { $0.document.size.width - 1 } }

    @Test func loweringDropsTheOldestAtOnce() {
        var h = history(steps: 30)
        let current = h.current.id
        h.limit = 10
        #expect(steps(h) == Array(21...30))
        #expect(h.current.id == current && h.currentIndex == 9 && !h.canRedo)
        #expect(h.undoName == "Step 30")
    }

    @Test func loweringKeepsTheCurrentStateAndEveryRedoStep() {
        var h = history(steps: 30)
        _ = h.jump(to: 5)
        let current = h.current.id
        h.limit = 10
        #expect(steps(h) == Array(5...30), "only the steps behind the current one can go")
        #expect(h.current.id == current && h.currentIndex == 0 && !h.canUndo && h.undo() == nil)
        for i in 6...30 { #expect(step(h.redo()) == i) }
        #expect(h.redo() == nil)
    }

    @Test func loweringDropsOnlyAsManyAsItNeedsTo() {
        var h = history(steps: 30)
        _ = h.jump(to: 25)
        h.limit = 10
        #expect(steps(h) == Array(21...30))
        #expect(step(h.current.document) == 25)
        #expect(step(h.undo()) == 24)
        #expect(step(h.redo()) == 25 && step(h.redo()) == 26)
        #expect(step(h.jump(to: 0)) == 21 && step(h.jump(to: 9)) == 30)
    }

    /// Redo steps can hold the list above the limit. The next edit drops them, and the list is back within it.
    @Test func theNextEditBringsTheListBackWithinTheLimit() {
        var h = history(steps: 30)
        _ = h.jump(to: 0)
        h.limit = 10
        #expect(h.entries.count == 31)
        h.record("Edit", document(100))
        #expect(steps(h) == [0, 100] && h.currentIndex == 1)
        for i in 101...120 { h.record("Edit", document(i)) }
        #expect(steps(h) == Array(111...120) && h.currentIndex == 9)
    }

    @Test func raisingKeepsEverythingAndMakesRoom() {
        var h = history(steps: 30, limit: 10)
        _ = h.undo()
        let before = h.entries.map(\.id)
        h.limit = 12
        #expect(h.entries.map(\.id) == before && h.currentIndex == 8 && h.canRedo, "a limit change is not a step")
        for i in 31...40 { h.record("Edit", document(i)) }
        #expect(h.entries.count == 12)
    }

    @Test func settingTheSameLimitChangesNothing() {
        var h = history(steps: 5, limit: 60)
        let before = h.entries.map(\.id)
        h.limit = 60
        #expect(h.entries.map(\.id) == before && h.currentIndex == 5)
    }

    @Test(arguments: [0, 1]) func aLimitTooSmallStillKeepsTheCurrentState(_ limit: Int) {
        var h = history(steps: 4)
        h.limit = limit
        #expect(steps(h) == [4] && h.currentIndex == 0)
        h.record("Edit", document(9))
        #expect(steps(h) == [9] && h.currentIndex == 0)
    }
}
