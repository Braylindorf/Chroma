/// An 8-bit single-channel image used for selections and byte layer masks. Row-major, top row first.
/// 0 = unselected / hidden, 255 = selected / revealed.
public struct GrayBuffer: Sendable, Equatable {
    /// Dense selections and layer masks must fit in a single native plane, at their stored depth.
    @TaskLocal package static var maximumMaskBytes = 1 << 30

    public private(set) var width: Int
    public private(set) var height: Int
    public var data: [UInt8]

    public init(width: Int, height: Int, value: UInt8 = 0) {
        self.width = width; self.height = height
        self.data = [UInt8](repeating: value, count: max(0, width * height))
    }
    public init(size: IntSize, value: UInt8 = 0) { self.init(width: size.width, height: size.height, value: value) }
    public init(width: Int, height: Int, data: [UInt8]) {
        precondition(data.count == width * height)
        self.width = width; self.height = height; self.data = data
    }

    public var size: IntSize { IntSize(width: width, height: height) }
    public var bounds: IntRect { IntRect(size: size) }

    /// Out-of-bounds reads return 0.
    @inline(__always) public subscript(x: Int, y: Int) -> UInt8 {
        get { (x >= 0 && y >= 0 && x < width && y < height) ? data[y * width + x] : 0 }
        set { if x >= 0 && y >= 0 && x < width && y < height { data[y * width + x] = newValue } }
    }
    /// 0…1 coverage.
    @inline(__always) public func value(_ x: Int, _ y: Int) -> Float { Float(self[x, y]) / 255 }

    /// Tight bounds of non-zero values, or nil if all zero.
    public func nonZeroBounds() -> IntRect? { nonZeroBounds(in: bounds) }

    /// Tight bounds of non-zero values inside `rect`, or nil if they are all zero there. Looks inward from the edges, so
    /// what lies between them isn't read.
    public func nonZeroBounds(in rect: IntRect) -> IntRect? {
        let r = rect.intersection(bounds)
        guard !r.isEmpty else { return nil }
        return data.withUnsafeBufferPointer { p in
            func isEmpty(_ y: Int) -> Bool {
                var bits: UInt8 = 0
                for i in (y * width + r.minX)..<(y * width + r.maxX) { bits |= p[i] }
                return bits == 0
            }
            guard let top = (r.minY..<r.maxY).first(where: { !isEmpty($0) }),
                  let bottom = (top..<r.maxY).last(where: { !isEmpty($0) }) else { return nil }
            var left = r.maxX, right = r.minX - 1
            for y in top...bottom {
                let row = y * width
                if let x = (r.minX..<left).first(where: { p[row + $0] != 0 }) { left = x }
                if let x = ((right + 1)..<r.maxX).last(where: { p[row + $0] != 0 }) { right = x }
            }
            return IntRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
    }

    public func cropped(to rect: IntRect, outside: UInt8 = 0) -> GrayBuffer {
        var out = GrayBuffer(width: max(0, rect.width), height: max(0, rect.height), value: outside)
        let r = rect.intersection(bounds)
        guard !r.isEmpty else { return out }
        for y in r.minY..<r.maxY {
            for x in r.minX..<r.maxX { out.data[(y - rect.y) * out.width + (x - rect.x)] = data[y * width + x] }
        }
        return out
    }

    public mutating func paste(_ src: GrayBuffer, at origin: IntPoint) {
        let r = IntRect(origin: origin, size: src.size).intersection(bounds)
        guard !r.isEmpty else { return }
        for y in r.minY..<r.maxY {
            for x in r.minX..<r.maxX { data[y * width + x] = src.data[(y - origin.y) * src.width + (x - origin.x)] }
        }
    }

    public func inverted() -> GrayBuffer {
        GrayBuffer(width: width, height: height, data: data.map { 255 - $0 })
    }
}
