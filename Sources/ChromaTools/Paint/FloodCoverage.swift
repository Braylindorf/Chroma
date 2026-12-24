import ChromaCore
import Foundation

/// Coverage in coordinates local to the fill area. Only reached tiles need storage.
/// One flood marks it. Once the flood ends, nothing changes and the paint workers can read it concurrently.
final class FloodCoverage: @unchecked Sendable {
    private let size: IntSize
    private let columns: Int
    /// The system backs the zeroed table with memory only where the flood touches it.
    private let table: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
    /// Each sample is 0 until the flood tests the pixel, then its coverage plus 1, or 255 for full coverage.
    private var tiles: [(pixels: UnsafeMutablePointer<UInt8>, count: Int)] = []
    private var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min

    var tileCount: Int { tiles.count }
    var storedBytes: Int { tiles.reduce(0) { $0 + $1.count } }
    var bounds: IntRect { nonZeroBounds() ?? .zero }

    init(size: IntSize) {
        self.size = size
        columns = (size.width + Tile.size - 1) / Tile.size
        let count = max(1, columns * ((size.height + Tile.size - 1) / Tile.size))
        table = Self.zeroed(count)
    }

    deinit {
        for tile in tiles { free(tile.pixels) }
        free(table)
    }

    private static func zeroed<T>(_ count: Int) -> UnsafeMutablePointer<T> {
        guard let memory = calloc(count, MemoryLayout<T>.stride) else { fatalError("Out of memory for fill coverage") }
        return memory.bindMemory(to: T.self, capacity: count)
    }

    /// Edge tiles store only the rest of the area, so a strip one pixel wide stays small.
    @inline(__always)
    private func tileWidth(_ column: Int) -> Int { min(Tile.size, size.width - column * Tile.size) }

    /// Out-of-bounds reads return 0.
    @inline(__always)
    subscript(_ x: Int, _ y: Int) -> UInt8 {
        let sample = sample(x, y)
        return sample == 0 || sample == 255 ? sample : sample - 1
    }

    /// Whether the flood marked the pixel, even with no coverage.
    @inline(__always)
    func isTested(_ x: Int, _ y: Int) -> Bool { sample(x, y) != 0 }

    @inline(__always)
    private func sample(_ x: Int, _ y: Int) -> UInt8 {
        guard x >= 0, y >= 0, x < size.width, y < size.height else { return 0 }
        let column = x / Tile.size, row = y / Tile.size
        guard let tile = table[row * columns + column] else { return 0 }
        return tile[(y - row * Tile.size) * tileWidth(column) + x - column * Tile.size]
    }

    /// Keeps every value except 254, which reads back as full coverage.
    @inline(__always)
    func mark(_ x: Int, _ y: Int, _ value: UInt8) {
        guard x >= 0, y >= 0, x < size.width, y < size.height else { return }
        let column = x / Tile.size, row = y / Tile.size
        let tile = table[row * columns + column] ?? allocate(column, row)
        tile[(y - row * Tile.size) * tileWidth(column) + x - column * Tile.size] = value == 255 ? 255 : value + 1
        guard value != 0 else { return }
        if x < minX { minX = x }
        if x > maxX { maxX = x }
        if y < minY { minY = y }
        if y > maxY { maxY = y }
    }

    @inline(never)
    private func allocate(_ column: Int, _ row: Int) -> UnsafeMutablePointer<UInt8> {
        let count = tileWidth(column) * min(Tile.size, size.height - row * Tile.size)
        let tile: UnsafeMutablePointer<UInt8> = Self.zeroed(count)
        table[row * columns + column] = tile
        tiles.append((tile, count))
        return tile
    }

    @inline(__always)
    func value(_ x: Int, _ y: Int) -> Float { Float(self[x, y]) / 255 }

    func nonZeroBounds() -> IntRect? {
        maxX < minX ? nil : IntRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}
