extension LayerMask {
    /// The mask is dense. Moving it far from the canvas can leave an enormous empty gap.
    package func canContainPaintArea(_ area: IntRect) -> Bool {
        let existing = bounds.offset(by: origin)
        guard !area.isEmpty, !existing.contains(area) else { return true }
        let expanded = existing.union(area)
        let (bytes, overflow) = expanded.width.multipliedReportingOverflow(by: expanded.height)
        return !overflow && bytes <= 256 * 1024 * 1024 / (is16Bit ? 2 : 1)
    }

    /// A linked mask can be offset on the canvas. Preserve the implicit default pixels
    /// when the editable buffer grows to cover a newly painted area.
    package mutating func containPaintArea(_ area: IntRect, canvas: IntRect) -> LayerMask? {
        let existing = bounds.offset(by: origin)
        guard !existing.contains(area) else { return nil }
        let before = self
        let expanded = existing.union(canvas)
        if adjustments != .standard {
            expandPaintTiles(to: expanded)
        } else if let wordBuffer {
            var replacement = GrayMask16(size: expanded.size, value: UInt16(defaultValue) * 257)
            replacement.paste(wordBuffer, at: origin - expanded.origin)
            setWordBuffer(replacement)
        } else {
            var replacement = GrayBuffer(size: expanded.size, value: defaultValue)
            replacement.paste(buffer, at: origin - expanded.origin)
            buffer = replacement
        }
        origin = expanded.origin
        // The same mask-local crop can now describe different pixels, even far from the dab.
        touch()
        return before
    }
}
