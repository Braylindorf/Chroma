import ChromaCore

extension GrayBuffer {
    /// Row copies for canvas-sized mask operations.
    func coverage(in rect: IntRect, outside: UInt8 = 0) -> GrayBuffer {
        var out = GrayBuffer(width: max(0, rect.width), height: max(0, rect.height), value: outside)
        out.placeCoverage(self, at: IntPoint(x: -rect.x, y: -rect.y))
        return out
    }

    mutating func placeCoverage(_ source: GrayBuffer, at origin: IntPoint, within region: IntRect? = nil) {
        let rect = IntRect(origin: origin, size: source.size).intersection(region ?? bounds).intersection(bounds)
        guard !rect.isEmpty else { return }
        let stride = width
        data.withUnsafeMutableBufferPointer { dest in
            source.data.withUnsafeBufferPointer { src in
                guard let destBase = dest.baseAddress, let srcBase = src.baseAddress else { return }
                for y in rect.minY..<rect.maxY {
                    let to = destBase.advanced(by: y * stride + rect.x)
                    let from = srcBase.advanced(by: (y - origin.y) * source.width + rect.x - origin.x)
                    to.update(from: from, count: rect.width)
                }
            }
        }
    }
}

extension Selection {
    /// Translate selected rows, keeping the canvas-sized mask required by the document.
    func translated(by delta: IntPoint, canvas: IntSize) -> Selection? {
        guard let bounds else { return nil }
        if delta == .zero && canvas == size { return self }
        let visible = bounds.offset(by: delta).intersection(IntRect(size: canvas))
        guard !visible.isEmpty else { return nil }
        var shifted = GrayBuffer(size: canvas)
        shifted.placeCoverage(mask, at: delta, within: visible)
        let result = Selection(mask: shifted, nonZeroWithin: visible)
        return result.isEmpty ? nil : result
    }
}
