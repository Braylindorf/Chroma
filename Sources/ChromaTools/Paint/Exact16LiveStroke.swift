import ChromaCore

/// Reconstructs live associated color from the pre-stroke tile and the unquantized dab mixture.
final class Exact16LiveStroke {
    private let destination: PaintDestination
    private let field: Exact16StrokeCoverage
    private let offset: IntPoint
    private var cachedCoord: TileCoord?
    private var cachedTile: CoverageTile?
    private var pickup: Exact16SmudgePickup?
    private(set) var failed = false

    init(destination: PaintDestination, field: Exact16StrokeCoverage) {
        self.destination = destination
        self.field = field
        offset = destination.original.offset
    }

    var failure: Bool { failed || pickup?.failed == true }

    func beginRead() {
        cachedCoord = nil
        cachedTile = nil
        if pickup?.failed == true { failed = true }
        pickup = nil
    }

    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        let original = destination.original.pixel(x, y)
        let u = x - offset.x, v = y - offset.y
        let coord = TileCoord(x: floorDiv(u, Tile.size), y: floorDiv(v, Tile.size))
        if cachedCoord != coord {
            cachedCoord = coord
            cachedTile = nil
            if field.contains(coord) {
                do {
                    cachedTile = try field.tile(at: coord)
                } catch {
                    failed = true
                }
            }
        }
        guard let tile = cachedTile else { return original }
        let index = (v - coord.y * Tile.size) * Tile.size + u - coord.x * Tile.size
        let coverage = tile.values[index] * (destination.selection?.value(x, y) ?? 1)
        guard coverage > 0 else { return original }
        return original + (tile.mixed[index] - original) * coverage
    }

    func capture(_ rect: IntRect, shouldContinue: () -> Bool) throws -> Exact16SmudgePickup {
        let snapshot: Exact16SmudgePickup
        if rect.area <= Exact16SmudgePickup.inlinePixelLimit {
            snapshot = Exact16SmudgePickup(packed: try captureInline(rect, shouldContinue: shouldContinue))
        } else {
            snapshot = try Exact16SmudgePickup(rect: rect, read: pixel, shouldContinue: shouldContinue)
        }
        pickup = snapshot
        return snapshot
    }

    private func captureInline(_ rect: IntRect, shouldContinue: () -> Bool) throws -> ContentAwarePixels {
        var pixels = ContentAwarePixels(rect: rect, image: destination.original)
        let local = rect.offset(by: .zero - offset)
        let selection = destination.selection
        let covered = selection.map { rect.intersection($0.bounds) } ?? rect
        try pixels.values.withUnsafeMutableBufferPointer { output in
            for coord in TiledSurface.tileCoords(covering: local) {
                guard shouldContinue() else { throw CancellationError() }
                guard field.contains(coord) else { continue }
                let state = try field.tile(at: coord)
                let tile = TiledSurface.tileRect(coord).offset(by: offset)
                let hit = tile.intersection(covered)
                guard !hit.isEmpty else { continue }
                state.mixed.withUnsafeBufferPointer { mixed in
                    state.values.withUnsafeBufferPointer { weights in
                        withOptionalBuffer(selection?.data) { selected in
                            for y in hit.minY..<hit.maxY {
                                var i = (y - tile.y) * Tile.size + hit.x - tile.x
                                var o = (y - rect.y) * rect.width + hit.x - rect.x
                                var s = y * (selection?.width ?? 0) + hit.x
                                for _ in hit.minX..<hit.maxX {
                                    defer { i += 1; o += 1; s += 1 }
                                    let k = weights[i] * (selected.isEmpty ? 1 : Float(selected[s]) / 255)
                                    guard k > 0 else { continue }
                                    let original = output[o]
                                    output[o] = original + (mixed[i] - original) * k
                                }
                            }
                        }
                    }
                }
            }
        }
        return pixels
    }

    func endRead() {
        // The field may reuse allocations while processing the writes for this dab.
        cachedCoord = nil
        cachedTile = nil
    }
}

/// One Smudge dab's immutable pickup. Large dabs stage the prior state on disk so overlapping
/// reads never see today's writes. The brush worker consumes this snapshot serially.
final class Exact16SmudgePickup: @unchecked Sendable {
    static let inlinePixelLimit = 8 * Tile.size * Tile.size
    let rect: IntRect
    private let packed: ContentAwarePixels?
    private let spill: Exact16StrokeCoverage?
    private var cachedCoord: TileCoord?
    private var cachedTile: CoverageTile?
    private(set) var failed = false

    init(packed: ContentAwarePixels) {
        rect = packed.rect
        self.packed = packed
        spill = nil
    }

    init(rect: IntRect, read: (Int, Int) -> SIMD4<Float>, shouldContinue: () -> Bool) throws {
        self.rect = rect
        packed = nil
        let spill = Exact16StrokeCoverage(capacity: 8, variable: true)
        for coord in TiledSurface.tileCoords(covering: rect) {
            guard shouldContinue() else { throw CancellationError() }
            let tile = TiledSurface.tileRect(coord)
            let overlap = rect.intersection(tile)
            try spill.tile(at: coord).mixed.withUnsafeMutableBufferPointer { output in
                for y in overlap.minY..<overlap.maxY {
                    guard shouldContinue() else { throw CancellationError() }
                    let row = (y - tile.y) * Tile.size - tile.x
                    for x in overlap.minX..<overlap.maxX { output[row + x] = read(x, y) }
                }
            }
        }
        self.spill = spill
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        if let packed { return packed[x, y] }
        guard let spill else { return .zero }
        let coord = TileCoord(x: floorDiv(x, Tile.size), y: floorDiv(y, Tile.size))
        if cachedCoord != coord {
            cachedCoord = coord
            do {
                cachedTile = try spill.tile(at: coord)
            } catch {
                cachedTile = nil
                failed = true
            }
        }
        let i = (y - coord.y * Tile.size) * Tile.size + x - coord.x * Tile.size
        return cachedTile?.mixed[i] ?? .zero
    }
}
