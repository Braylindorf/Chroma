@testable import ChromaCore
import Foundation
import Testing

@Suite struct HistorySnapshotTests {
    private func document(_ name: String = "Layer") -> Document {
        Document(size: IntSize(width: 300, height: 300), layers: [.pixels(name, buffer: PixelBuffer(width: 300, height: 300, fill: .black))])
    }

    @Test func namesTakeTheLowestUnusedNumber() {
        var s = HistorySnapshots()
        let ids = (0..<3).map { _ in s.add(document(), stateID: UUID()) }
        #expect(s.all.map(\.name) == ["Snapshot 1", "Snapshot 2", "Snapshot 3"])
        s.remove(ids[1])
        s.add(document(), stateID: UUID())
        #expect(s.all.map(\.name) == ["Snapshot 1", "Snapshot 3", "Snapshot 2"], "the gap is filled, and the newest is last")
        s.rename(ids[0], to: "Before color")
        s.rename(ids[2], to: "Snapshot 4")
        s.add(document(), stateID: UUID())
        s.add(document(), stateID: UUID())
        s.add(document(), stateID: UUID())
        #expect(s.all.map(\.name) == ["Before color", "Snapshot 4", "Snapshot 2", "Snapshot 1", "Snapshot 3", "Snapshot 5"],
                "a name a person typed counts as used")
    }

    @Test func renamingTrimsAndKeepsTheNameWhenThereIsNothingToChange() {
        var s = HistorySnapshots()
        let id = s.add(document(), stateID: UUID())
        let changed = [" \n", "Snapshot 1 ", "  Final  "].map { s.rename(id, to: $0) }
        #expect(changed == [false, false, true] && s[id]?.name == "Final")
        let unknown = s.rename(UUID(), to: "Nobody")
        #expect(!unknown && s.all.map(\.name) == ["Final"])
    }

    @Test func removingLeavesTheOthers() {
        var s = HistorySnapshots()
        let a = s.add(document("A"), stateID: UUID()), b = s.add(document("B"), stateID: UUID())
        let removed = [a, a].map { s.remove($0) }
        #expect(removed == [true, false] && s[a] == nil && s[b]?.document.layers[0].name == "B")
        s.remove(b)
        #expect(s.isEmpty)
    }

    @Test func aSnapshotSharesPixelsAndGoesWithThem() throws {
        var s = HistorySnapshots()
        weak var tile: TileStorage?
        var id: HistorySnapshot.ID?
        try autoreleasepool {
            var d = document()
            let coordinate = TileCoord(x: 0, y: 0)
            d.layers[0].withPixels { $0.write(PixelBuffer(width: 5, height: 5, fill: .white), atDocument: .zero) }
            id = s.add(d, stateID: UUID())
            let storage = try #require(d.layers[0].raster?.surface.tiles[coordinate]?.storage)
            #expect(s.all[0].document.layers[0].raster?.surface.tiles[coordinate]?.storage === storage, "no pixels are copied")
            tile = storage
        }
        #expect(tile != nil, "the snapshot keeps the state alive on its own")
        s.remove(try #require(id))
        #expect(tile == nil, "and lets it go when removed")
    }

    @Test func everyStepHasItsOwnStateUnlessItBringsOneBack() {
        var h = History(initial: document(), limit: 3)
        let first = h.current.stateID
        h.record("Brush", document())
        #expect(h.current.stateID != first)
        h.record("Restore Snapshot 1", document(), stateID: first)
        #expect(h.current.stateID == first && h.current.id != h.entries[0].id)
        _ = h.undo()
        #expect(h.current.stateID != first)
        _ = h.redo()
        #expect(h.current.stateID == first, "undo and redo move between states, they don't make new ones")
    }
}
