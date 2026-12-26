import ChromaCore
import Synchronization

/// The visible image for tools that sample all layers in 8-bit and half-float documents. It composites a block when a
/// tool first reads it, so a stroke pays for the area it touches and not for the canvas. Blocks stay until the stroke ends.
/// A fill reads pixel by pixel. Once it has reached several blocks it gets its missing neighbors along with the next one,
/// because every request waits for the GPU.
final class PaintComposite: @unchecked Sendable {
    private typealias Pixel = SIMD4<Float16>
    static let blockSide = 512
    /// The blocks a fill reaches before it composites more than it asked for.
    static let singleBlocks = 4
    /// The most blocks on each side of one request.
    static let groupSide = 2

    private struct State {
        var failed = false
        var allocatedPixels = 0
        var loads = 0
    }

    private let bounds: IntRect
    private let columns: Int, count: Int
    /// A block is written once, under `state`, and never changes after its address is published.
    private let blocks: UnsafeMutablePointer<Atomic<UnsafeMutablePointer<SIMD4<Float16>>?>>
    private let sample: @Sendable (IntRect) throws -> PixelBuffer
    private let state = Mutex(State())

    /// `sample` returns the composite of a rectangle of the canvas. It is called for one rectangle at a time.
    init(size: IntSize, sample: @escaping @Sendable (IntRect) throws -> PixelBuffer) {
        bounds = IntRect(size: size)
        columns = (size.width + Self.blockSide - 1) / Self.blockSide
        count = columns * ((size.height + Self.blockSide - 1) / Self.blockSide)
        blocks = .allocate(capacity: max(count, 1))
        for i in 0..<count { (blocks + i).initialize(to: Atomic(nil)) }
        self.sample = sample
    }

    deinit {
        for i in 0..<count { blocks[i].load(ordering: .relaxed)?.deallocate() }
        blocks.deinitialize(count: count)
        blocks.deallocate()
    }

    var failed: Bool { state.withLock { $0.failed } }
    var allocatedPixels: Int { state.withLock { $0.allocatedPixels } }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else { return .zero }
        let side = Self.blockSide, column = x / side, row = y / side
        guard let block = blocks[row * columns + column].load(ordering: .acquiring) ?? load(column, row) else { return .zero }
        let width = min(side, bounds.width - column * side)
        let pixel = block[(y - row * side) * width + x - column * side]
        // Converting the whole vector checks the system version for each pixel, which costs as much as the read.
        return SIMD4(Float(pixel.x), Float(pixel.y), Float(pixel.z), Float(pixel.w))
    }

    private func load(_ column: Int, _ row: Int) -> UnsafeMutablePointer<SIMD4<Float16>>? {
        state.withLock { state in
            // Another reader can have loaded it first.
            guard !state.failed, isMissing(column, row) else { return }
            state.loads += 1
            composite(state.loads > Self.singleBlocks ? missingGroup(column, row) : [IntPoint(x: column, y: row)], &state)
        }
        return blocks[row * columns + column].load(ordering: .acquiring)
    }

    private func isMissing(_ column: Int, _ row: Int) -> Bool {
        blocks[row * columns + column].load(ordering: .acquiring) == nil
    }

    /// The missing blocks around one, as a rectangle without a stored block, within a group on a fixed grid.
    private func missingGroup(_ column: Int, _ row: Int) -> [IntPoint] {
        let side = Self.groupSide, left = column / side * side, top = row / side * side
        var xs = column...column, ys = row...row
        while xs.lowerBound > left, isMissing(xs.lowerBound - 1, row) { xs = xs.lowerBound - 1...xs.upperBound }
        while xs.upperBound + 1 < min(left + side, columns), isMissing(xs.upperBound + 1, row) { xs = xs.lowerBound...xs.upperBound + 1 }
        func isFree(_ y: Int) -> Bool { xs.allSatisfy { isMissing($0, y) } }
        while ys.lowerBound > top, isFree(ys.lowerBound - 1) { ys = ys.lowerBound - 1...ys.upperBound }
        while ys.upperBound + 1 < min(top + side, count / columns), isFree(ys.upperBound + 1) { ys = ys.lowerBound...ys.upperBound + 1 }
        return ys.flatMap { y in xs.map { IntPoint(x: $0, y: y) } }
    }

    /// Composites the missing blocks under `rect` together, which takes far fewer trips to the GPU than one at a time.
    func prepare(_ rect: IntRect) {
        let rect = rect.intersection(bounds), side = Self.blockSide
        guard !rect.isEmpty else { return }
        let rows = rect.minY / side...(rect.maxY - 1) / side, columns = rect.minX / side...(rect.maxX - 1) / side
        guard rows.contains(where: { row in columns.contains { isMissing($0, row) } }) else { return }
        state.withLock { state in
            let step = 4
            for top in stride(from: rows.lowerBound, through: rows.upperBound, by: step) {
                for left in stride(from: columns.lowerBound, through: columns.upperBound, by: step) {
                    guard !state.failed else { return }
                    let missing = (top...min(top + step - 1, rows.upperBound)).flatMap { row in
                        (left...min(left + step - 1, columns.upperBound)).filter { isMissing($0, row) }.map { IntPoint(x: $0, y: row) }
                    }
                    composite(missing, &state)
                }
            }
        }
    }

    /// Composites the rectangle around `missing` and stores those blocks.
    private func composite(_ missing: [IntPoint], _ state: inout State) {
        let areas = missing.map { blockRect($0) }
        guard let area = areas.reduce(nil as IntRect?, { $0.union($1) }) else { return }
        guard let image = try? sample(area), image.size == area.size else { state.failed = true; return }
        for (block, rect) in zip(missing, areas) {
            state.allocatedPixels += store(image, at: area.origin, in: rect, blocks: block.y * columns + block.x)
        }
    }

    private func blockRect(_ block: IntPoint) -> IntRect {
        let side = Self.blockSide
        return IntRect(x: block.x * side, y: block.y * side, width: side, height: side).intersection(bounds)
    }

    private func store(_ image: PixelBuffer, at origin: IntPoint, in rect: IntRect, blocks index: Int) -> Int {
        let capacity = rect.area
        let block = UnsafeMutablePointer<Pixel>.allocate(capacity: capacity)
        block.initialize(repeating: .zero, count: capacity)
        image.data.withUnsafeBytes { source in
            guard let source = source.baseAddress else { return }
            for y in rect.minY..<rect.maxY {
                let offset = ((y - origin.y) * image.width + rect.x - origin.x) * PixelBuffer.bytesPerPixel
                UnsafeMutableRawPointer(block + (y - rect.y) * rect.width)
                    .copyMemory(from: source + offset, byteCount: rect.width * PixelBuffer.bytesPerPixel)
            }
        }
        blocks[index].store(block, ordering: .releasing)
        return capacity
    }

    func read(_ rect: IntRect) -> PixelBuffer {
        prepare(rect)
        var result = PixelBuffer(size: rect.size)
        let hit = rect.intersection(bounds), side = Self.blockSide
        guard !hit.isEmpty else { return result }
        result.data.withUnsafeMutableBytes { output in
            guard let output = output.baseAddress else { return }
            for row in hit.minY / side...(hit.maxY - 1) / side {
                for column in hit.minX / side...(hit.maxX - 1) / side {
                    guard let block = blocks[row * columns + column].load(ordering: .acquiring) else { continue }
                    let stored = blockRect(IntPoint(x: column, y: row))
                    let part = stored.intersection(hit)
                    for y in part.minY..<part.maxY {
                        let target = ((y - rect.y) * rect.width + part.x - rect.x) * PixelBuffer.bytesPerPixel
                        let source = (y - stored.y) * stored.width + part.x - stored.x
                        (output + target).copyMemory(from: block + source, byteCount: part.width * PixelBuffer.bytesPerPixel)
                    }
                }
            }
        }
        return result
    }
}
