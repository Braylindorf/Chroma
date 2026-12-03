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
        var m = GrayBuffer(size: canvas)
        let r = rect.intersection(IntRect(size: canvas))
        if !r.isEmpty {
            for y in r.minY..<r.maxY { for x in r.minX..<r.maxX { m.data[y * canvas.width + x] = 255 } }
        }
        self.init(mask: m)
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
                if samples[start..<(start + bounds.width)].contains(where: { $0 != 0 && $0 != 255 }) { return false }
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
        switch mode {
        case .replace: mask = other.mask
        case .add: for i in mask.data.indices { mask.data[i] = max(mask.data[i], other.mask.data[i]) }
        case .subtract: for i in mask.data.indices { mask.data[i] = UInt8(Int(mask.data[i]) * (255 - Int(other.mask.data[i])) / 255) }
        case .intersect: for i in mask.data.indices { mask.data[i] = UInt8(Int(mask.data[i]) * Int(other.mask.data[i]) / 255) }
        }
        bounds = mask.nonZeroBounds(); revision = Revision.next()
    }

    public func inverted() -> Selection { Selection(mask: mask.inverted()) }
}
