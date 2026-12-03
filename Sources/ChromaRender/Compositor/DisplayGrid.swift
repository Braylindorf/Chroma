import ChromaCore

/// A power-of-two grid anchored at document pixel (0, 0), including for negative layer offsets.
struct DisplayGrid: Hashable, Sendable {
    let factor: Int
    static let full = Self(factor: 1)

    func covering(_ rect: IntRect) -> IntRect {
        let x = floorDiv(rect.x, factor), y = floorDiv(rect.y, factor)
        guard !rect.isEmpty else { return IntRect(origin: IntPoint(x: x, y: y), size: .zero) }
        return IntRect(x: x, y: y, width: ceil(rect.maxX) - x, height: ceil(rect.maxY) - y)
    }

    func documentRect(_ rect: IntRect) -> IntRect {
        IntRect(x: rect.x * factor, y: rect.y * factor, width: rect.width * factor, height: rect.height * factor)
    }

    /// A texel belongs to the source tile containing the first pixel in its box.
    func tileRect(_ coord: TileCoord, offset: IntPoint) -> IntRect {
        let source = TiledSurface.tileRect(coord).offset(by: offset)
        return IntRect(x: ceil(source.x), y: ceil(source.y), width: Tile.size / factor, height: Tile.size / factor)
    }

    private func ceil(_ value: Int) -> Int { -floorDiv(-value, factor) }
}
