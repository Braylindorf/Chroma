import Foundation

/// A named state kept beside the undo steps. Like a step, it shares every unchanged tile with the document.
public struct HistorySnapshot: Identifiable, Sendable {
    public let id = UUID()
    public fileprivate(set) var name: String
    public let document: Document
    /// The `HistoryEntry.stateID` it was taken from.
    public let stateID: UUID
}

/// The snapshots of one open document, oldest first. They stay until removed, however many steps follow, and are
/// not written to files.
public struct HistorySnapshots: Sendable {
    public private(set) var all: [HistorySnapshot] = []

    public init() {}

    public var isEmpty: Bool { all.isEmpty }
    public subscript(id: HistorySnapshot.ID) -> HistorySnapshot? { all.first { $0.id == id } }

    /// Keeps `document` as "Snapshot N", with the lowest number no snapshot's name uses.
    @discardableResult
    public mutating func add(_ document: Document, stateID: UUID) -> HistorySnapshot.ID {
        let names = Set(all.map(\.name))
        var n = 1
        while names.contains("Snapshot \(n)") { n += 1 }
        let snapshot = HistorySnapshot(name: "Snapshot \(n)", document: document, stateID: stateID)
        all.append(snapshot)
        return snapshot.id
    }

    /// Trims the name. Returns false, changing nothing, when that leaves no name or the one it has.
    @discardableResult
    public mutating func rename(_ id: HistorySnapshot.ID, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = all.firstIndex(where: { $0.id == id }), all[i].name != name else { return false }
        all[i].name = name
        return true
    }

    @discardableResult
    public mutating func remove(_ id: HistorySnapshot.ID) -> Bool {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return false }
        all.remove(at: i)
        return true
    }
}
