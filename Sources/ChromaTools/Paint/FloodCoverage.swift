import ChromaCore

/// Coverage in coordinates local to the fill area. Only reached tiles need storage.
/// Once the flood ends the paint workers can read the same snapshot concurrently.
struct FloodCoverage: Sendable {
    private var rows: [[GrayBuffer?]]
    private let size: IntSize
    private let columns: Int
    private(set) var bounds = IntRect.zero
    var tileCount: Int { rows.reduce(0) { $0 + $1.count(where: { $0 != nil }) } }
    var storedBytes: Int {
        rows.reduce(0) { total, row in total + row.reduce(0) { $0 + ($1?.data.count ?? 0) } }
    }

    init(size: IntSize) {
        self.size = size
        columns = (size.width + Tile.size - 1) / Tile.size
        rows = Array(repeating: [], count: (size.height + Tile.size - 1) / Tile.size)
    }

    @inline(__always)
    subscript(_ x: Int, _ y: Int) -> UInt8 {
        let row = rows[y / Tile.size]
        guard !row.isEmpty else { return 0 }
        return row[x / Tile.size]?[x % Tile.size, y % Tile.size] ?? 0
    }

    @inline(__always)
    mutating func mark(_ x: Int, _ y: Int, _ value: UInt8) {
        guard value != 0 else { return }
        let i = y / Tile.size, j = x / Tile.size
        if rows[i].isEmpty { rows[i] = Array(repeating: nil, count: columns) }
        if rows[i][j] == nil {
            rows[i][j] = GrayBuffer(width: min(Tile.size, size.width - j * Tile.size),
                                    height: min(Tile.size, size.height - i * Tile.size))
        }
        rows[i][j]?[x % Tile.size, y % Tile.size] = value
        if !bounds.contains(IntPoint(x: x, y: y)) {
            bounds = bounds.union(IntRect(x: x, y: y, width: 1, height: 1))
        }
    }

    func value(_ x: Int, _ y: Int) -> Float { Float(self[x, y]) / 255 }
    func nonZeroBounds() -> IntRect? { bounds.isEmpty ? nil : bounds }
}
