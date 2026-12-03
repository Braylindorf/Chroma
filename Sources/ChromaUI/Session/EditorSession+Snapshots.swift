// History snapshots, and new documents from a recorded state (the History panel). Every command settles unfinished work
// the way a history jump does.
import ChromaCore
import Foundation

extension EditorSession {
    /// Keeps the current state as "Snapshot N". The copy shares the document's pixels.
    @discardableResult
    func takeSnapshot() -> HistorySnapshot.ID {
        settleForHistory()
        return snapshots.add(committedDocument, stateID: history.current.stateID)
    }

    /// Brings a snapshot back as a new step. Does nothing when the document is already in that state.
    func restoreSnapshot(_ id: HistorySnapshot.ID) {
        settleForHistory()
        guard let snapshot = snapshots[id], snapshot.stateID != history.current.stateID else { return }
        recordRestoring(snapshot.document, stateID: snapshot.stateID, name: "Restore \(snapshot.name)")
    }

    func renameSnapshot(_ id: HistorySnapshot.ID, to name: String) {
        var renamed = snapshots
        if renamed.rename(id, to: name) { snapshots = renamed }
    }

    func deleteSnapshot(_ id: HistorySnapshot.ID) {
        guard snapshots[id] != nil else { return }
        snapshots.remove(id)
    }

    /// A recorded state a new document can start from.
    enum RecordedState: Equatable {
        case current
        case step(HistoryEntry.ID)
        case snapshot(HistorySnapshot.ID)
    }

    /// Opens a state as an untitled document with one history step. The two documents share unchanged pixels, which are
    /// copied on the first write from either side.
    @discardableResult
    func newDocument(from state: RecordedState) -> EditorSession? {
        // Settling can commit a released stroke, which drops undone steps or the oldest one. The step that was chosen is
        // the one that opens.
        let recorded: Document? = switch state {
        case .current: nil
        case .step(let id): history.entries.first { $0.id == id }?.document
        case .snapshot(let id): snapshots[id]?.document
        }
        if state != .current, recorded == nil { return nil }
        settleForHistory()
        let copy = EditorSession(document: recorded.map(keepingSessionChoices) ?? committedDocument, name: displayName + " copy", app: app)
        copy.markNeverSaved()
        return app.present(copy)
    }
}
