/// A top-left, row-major layer-mask plane. Selections keep their own byte storage.
package struct GrayMask16: Sendable, Equatable {
    package let size: IntSize
    package var data: [UInt16]

    package init(size: IntSize, data: [UInt16]) {
        precondition(data.count == size.width * size.height)
        self.size = size
        self.data = data
    }

    package init(size: IntSize, value: UInt16) {
        self.init(size: size, data: [UInt16](repeating: value, count: size.width * size.height))
    }

    package mutating func invert() {
        data.withUnsafeMutableBufferPointer { words in
            for i in words.indices { words[i] = ~words[i] }
        }
    }

    package mutating func paste(_ source: GrayMask16, at offset: IntPoint) {
        let overlap = IntRect(origin: offset, size: source.size).intersection(IntRect(size: size))
        guard !overlap.isEmpty else { return }
        data.withUnsafeMutableBufferPointer { destination in
            source.data.withUnsafeBufferPointer { samples in
                for y in overlap.minY..<overlap.maxY {
                    let input = (y - offset.y) * source.size.width + overlap.x - offset.x
                    let output = y * size.width + overlap.x
                    destination.baseAddress?.advanced(by: output).update(from: samples.baseAddress!.advanced(by: input),
                                                                        count: overlap.width)
                }
            }
        }
    }

    package func cropped(to rect: IntRect, outside: UInt16) -> Self {
        var result = Self(size: rect.isEmpty ? .zero : rect.size, value: outside)
        result.paste(self, at: .zero - rect.origin)
        return result
    }
}
