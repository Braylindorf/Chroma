import Foundation

public struct HistoryEntry: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let document: Document
    public let date = Date()
    /// Names the recorded state. A step that restores a snapshot has the ID of the step the snapshot was taken at.
    public internal(set) var stateID = UUID()
}

/// Linear undo history of whole-document snapshots. Snapshots share unchanged tiles, so each
/// entry costs roughly the pixels its action touched.
public struct History: Sendable {
    public private(set) var entries: [HistoryEntry]
    public private(set) var currentIndex: Int
    public var limit: Int

    public init(initial: Document, name: String = "Open", limit: Int = 60) {
        entries = [HistoryEntry(name: name, document: initial)]
        currentIndex = 0
        self.limit = limit
    }

    public var current: HistoryEntry { entries[currentIndex] }
    public var canUndo: Bool { currentIndex > 0 }
    public var canRedo: Bool { currentIndex < entries.count - 1 }
    public var undoName: String? { canUndo ? entries[currentIndex].name : nil }
    public var redoName: String? { canRedo ? entries[currentIndex + 1].name : nil }

    /// Records a new state after `name`, discarding any redo states. `stateID` is given when the state is one
    /// recorded before.
    public mutating func record(_ name: String, _ document: Document, stateID: UUID = UUID()) {
        if canRedo { entries.removeSubrange((currentIndex + 1)...) }
        entries.append(HistoryEntry(name: name, document: document, stateID: stateID))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        currentIndex = entries.count - 1
    }

    public mutating func undo() -> Document? {
        guard canUndo else { return nil }
        currentIndex -= 1
        return entries[currentIndex].document
    }
    public mutating func redo() -> Document? {
        guard canRedo else { return nil }
        currentIndex += 1
        return entries[currentIndex].document
    }
    /// Jumps to any entry (History panel click).
    public mutating func jump(to index: Int) -> Document {
        currentIndex = clamp(index, 0, entries.count - 1)
        return entries[currentIndex].document
    }
}
