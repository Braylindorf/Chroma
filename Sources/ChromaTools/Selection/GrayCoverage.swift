import ChromaCore

extension GrayBuffer {
    /// Row copies for canvas-sized mask operations.
    func coverage(in rect: IntRect, outside: UInt8 = 0) -> GrayBuffer {
        var out = GrayBuffer(width: max(0, rect.width), height: max(0, rect.height), value: outside)
        out.placeCoverage(self, at: IntPoint(x: -rect.x, y: -rect.y))
        return out
    }

    mutating func placeCoverage(_ source: GrayBuffer, at origin: IntPoint) {
        let rect = IntRect(origin: origin, size: source.size).intersection(bounds)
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
