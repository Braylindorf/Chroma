import ChromaCore
import Synchronization

/// The visible image for tools that sample all layers in 8-bit and half-float documents. It composites a block when a
/// tool first reads it, so a stroke pays for the area it touches and not for the canvas. Blocks stay until the stroke ends.
final class PaintComposite: @unchecked Sendable {
    private typealias Pixel = SIMD4<Float16>
    static let blockSide = 512

    private let bounds: IntRect
    private let columns: Int, count: Int
    /// A block is written once, under `failure`, and never changes after its address is published.
    private let blocks: UnsafeMutablePointer<Atomic<UnsafeMutablePointer<SIMD4<Float16>>?>>
    private let sample: @Sendable (IntRect) throws -> PixelBuffer
    private let failure = Mutex(false)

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

    var failed: Bool { failure.withLock { $0 } }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else { return .zero }
        let side = Self.blockSide, column = x / side, row = y / side
        guard let block = blocks[row * columns + column].load(ordering: .acquiring) ?? load(column, row) else { return .zero }
        return SIMD4<Float>(block[(y - row * side) * side + x - column * side])
    }

    private func load(_ column: Int, _ row: Int) -> UnsafeMutablePointer<SIMD4<Float16>>? {
        prepare(IntRect(x: column * Self.blockSide, y: row * Self.blockSide, width: 1, height: 1))
        return blocks[row * columns + column].load(ordering: .acquiring)
    }

    /// Composites the missing blocks under `rect` together, which takes far fewer trips to the GPU than one at a time.
    func prepare(_ rect: IntRect) {
        let rect = rect.intersection(bounds), side = Self.blockSide
        guard !rect.isEmpty else { return }
        let rows = rect.minY / side...(rect.maxY - 1) / side, columns = rect.minX / side...(rect.maxX - 1) / side
        func isMissing(_ column: Int, _ row: Int) -> Bool {
            blocks[row * self.columns + column].load(ordering: .acquiring) == nil
        }
        guard rows.contains(where: { row in columns.contains { isMissing($0, row) } }) else { return }
        failure.withLock { failed in
            let step = 4
            for top in stride(from: rows.lowerBound, through: rows.upperBound, by: step) {
                for left in stride(from: columns.lowerBound, through: columns.upperBound, by: step) {
                    guard !failed else { return }
                    let missing = (top...min(top + step - 1, rows.upperBound)).flatMap { row in
                        (left...min(left + step - 1, columns.upperBound)).filter { isMissing($0, row) }.map { IntPoint(x: $0, y: row) }
                    }
                    let areas = missing.map { blockRect($0) }
                    guard let area = areas.reduce(nil as IntRect?, { $0.union($1) }) else { continue }
                    guard let image = try? sample(area), image.size == area.size else { failed = true; return }
                    for (block, rect) in zip(missing, areas) {
                        store(image, at: area.origin, in: rect, blocks: block.y * self.columns + block.x)
                    }
                }
            }
        }
    }

    private func blockRect(_ block: IntPoint) -> IntRect {
        let side = Self.blockSide
        return IntRect(x: block.x * side, y: block.y * side, width: side, height: side).intersection(bounds)
    }

    private func store(_ image: PixelBuffer, at origin: IntPoint, in rect: IntRect, blocks index: Int) {
        let side = Self.blockSide
        let block = UnsafeMutablePointer<Pixel>.allocate(capacity: side * side)
        block.initialize(repeating: .zero, count: side * side)
        image.data.withUnsafeBytes { source in
            guard let source = source.baseAddress else { return }
            for y in rect.minY..<rect.maxY {
                let offset = ((y - origin.y) * image.width + rect.x - origin.x) * PixelBuffer.bytesPerPixel
                UnsafeMutableRawPointer(block + (y - rect.y) * side)
                    .copyMemory(from: source + offset, byteCount: rect.width * PixelBuffer.bytesPerPixel)
            }
        }
        blocks[index].store(block, ordering: .releasing)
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
                    let part = blockRect(IntPoint(x: column, y: row)).intersection(hit)
                    for y in part.minY..<part.maxY {
                        let target = ((y - rect.y) * rect.width + part.x - rect.x) * PixelBuffer.bytesPerPixel
                        (output + target).copyMemory(from: block + (y - row * side) * side + part.x - column * side,
                                                     byteCount: part.width * PixelBuffer.bytesPerPixel)
                    }
                }
            }
        }
        return result
    }
}
