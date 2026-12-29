public enum SelectionMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case replace, add, subtract, intersect
    public var id: String { rawValue }
}

/// A pixel selection: a canvas-sized 8-bit coverage mask. `Document.selection == nil` means
/// "nothing selected" (tools then affect the whole layer).
public struct Selection: Sendable, Equatable {
    public private(set) var mask: GrayBuffer
    /// Tight bounds of non-zero coverage, nil when empty. Kept current by every mutating API.
    public private(set) var bounds: IntRect?
    public private(set) var revision: UInt64

    public init(size: IntSize) {
        mask = GrayBuffer(size: size)
        bounds = nil
        revision = Revision.next()
    }
    public init(mask: GrayBuffer) {
        self.mask = mask
        bounds = mask.nonZeroBounds()
        revision = Revision.next()
    }
    /// A mask whose non-zero pixels all lie inside `region`; bounds are scanned there only, not over the
    /// whole canvas (shapes rasterized into a known rectangle).
    public init(mask: GrayBuffer, nonZeroWithin region: IntRect) {
        self.mask = mask
        bounds = mask.nonZeroBounds(in: region)
        revision = Revision.next()
    }
    /// Hard-edged rectangle, clipped to the canvas.
    public init(rect: IntRect, canvas: IntSize) {
        let r = rect.intersection(IntRect(size: canvas))
        revision = Revision.next()
        bounds = r.isEmpty ? nil : r
        if r.size == canvas {
            mask = GrayBuffer(size: canvas, value: 255)
            return
        }
        mask = GrayBuffer(size: canvas)
        guard !r.isEmpty else { return }
        mask.data.withUnsafeMutableBufferPointer { pixels in
            guard let start = pixels.baseAddress else { return }
            for y in r.minY..<r.maxY {
                (start + y * canvas.width + r.x).update(repeating: 255, count: r.width)
            }
        }
    }
    public static func all(_ canvas: IntSize) -> Selection { Selection(rect: IntRect(size: canvas), canvas: canvas) }

    public var size: IntSize { mask.size }
    public var isEmpty: Bool { bounds == nil }

    /// True when every pixel is either fully selected or outside the selection.
    public var isHardEdged: Bool {
        guard let bounds else { return true }
        return mask.data.withUnsafeBufferPointer { samples in
            for y in bounds.minY..<bounds.maxY {
                let start = y * mask.width + bounds.x
                var softest: UInt8 = 0
                // 255 and 0 come out as 0 and 1. Without an early exit in the row, many samples go at once.
                for i in start..<(start + bounds.width) { softest = max(softest, samples[i] &+ 1) }
                if softest > 1 { return false }
            }
            return true
        }
    }

    /// 0…1 coverage at a document pixel (0 outside the canvas).
    @inline(__always) public func coverage(_ x: Int, _ y: Int) -> Float { mask.value(x, y) }

    /// Replace the mask wholesale (recomputes bounds).
    public mutating func setMask(_ m: GrayBuffer) {
        precondition(m.size == mask.size, "selection mask must stay canvas-sized")
        mask = m; bounds = m.nonZeroBounds(); revision = Revision.next()
    }
    /// Edit the mask in place (recomputes bounds afterwards).
    public mutating func modifyMask(_ body: (inout GrayBuffer) -> Void) {
        body(&mask)
        precondition(mask.size == size)
        bounds = mask.nonZeroBounds(); revision = Revision.next()
    }

    /// Edits the mask inside `rect` only (the body may only change pixels there). Bounds are updated by
    /// scanning `rect` rather than the whole canvas: a stroke that grows the selection a little at a time
    /// stays cheap on a large document. The full mask is rescanned only when the edit reaches an edge of
    /// the current bounds and `grows` is false (a subtraction may have cleared the outermost pixels).
    public mutating func modifyMask(in rect: IntRect, grows: Bool, _ body: (inout GrayBuffer) -> Void) {
        let r = rect.intersection(mask.bounds)
        body(&mask)
        precondition(mask.size == size)
        revision = Revision.next()
        guard !r.isEmpty else { return }
        let inside = mask.nonZeroBounds(in: r)
        guard let old = bounds else { bounds = inside; return }
        let union = inside.map { old.union($0) } ?? old
        if grows {
            bounds = union
        } else if r.minX <= old.minX || r.minY <= old.minY || r.maxX >= old.maxX || r.maxY >= old.maxY {
            bounds = mask.nonZeroBounds()
        } else {
            // The outermost rows and columns lie outside the edit, so they still hold coverage.
            bounds = union
        }
    }

    public mutating func combine(_ other: Selection, mode: SelectionMode) {
        precondition(other.size == size)
        revision = Revision.next()
        if mode == .replace || (mode == .add && isEmpty) {
            mask = other.mask
            bounds = other.bounds
            return
        }
        guard let old = bounds else { return }
        let incoming = other.bounds ?? .zero
        let region = mode == .add ? incoming : old.intersection(incoming)
        // Intersection must clear the part of the old selection outside the overlap.
        // Start from zero there instead of visiting each discarded pixel.
        let width = size.width
        if mode == .intersect {
            var result = GrayBuffer(size: size)
            if !region.isEmpty {
                result.data.withUnsafeMutableBufferPointer { dest in
                    mask.data.withUnsafeBufferPointer { a in
                        other.mask.data.withUnsafeBufferPointer { b in
                            for y in region.minY..<region.maxY {
                                for i in (y * width + region.minX)..<(y * width + region.maxX) {
                                    dest[i] = UInt8(Int(a[i]) * Int(b[i]) / 255)
                                }
                            }
                        }
                    }
                }
            }
            mask = result
            bounds = mask.nonZeroBounds(in: region)
            return
        }
        guard !region.isEmpty else { return }
        mask.data.withUnsafeMutableBufferPointer { dest in
            other.mask.data.withUnsafeBufferPointer { source in
                for y in region.minY..<region.maxY {
                    let row = (y * width + region.minX)..<(y * width + region.maxX)
                    if mode == .add {
                        for i in row { dest[i] = max(dest[i], source[i]) }
                    } else {
                        for i in row { dest[i] = UInt8(Int(dest[i]) * (255 - Int(source[i])) / 255) }
                    }
                }
            }
        }
        if mode == .add {
            bounds = old.union(incoming)
        } else if region.minX == old.minX || region.minY == old.minY || region.maxX == old.maxX || region.maxY == old.maxY {
            bounds = mask.nonZeroBounds(in: old)
        }
    }

    public func inverted() -> Selection { Selection(mask: mask.inverted()) }
}
