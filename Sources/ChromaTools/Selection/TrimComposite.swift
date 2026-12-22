import ChromaCore
import Dispatch
import Foundation
import Synchronization

/// Trim needs the visible pixels, including masks and opacity. ChromaTools has no ChromaRender dependency.
enum TrimComposite {
    /// Finds the trim rectangle before encoding, so tiny nonzero coverage and color differences
    /// survive the same CPU composite used by legacy Trim.
    static func exactBounds(_ doc: Document, transparent: Bool) -> IntRect? {
        let composite = CPUComposite(doc)
        if transparent {
            return edges(in: composite.coveredBounds(in: doc.bounds)) { composite.pixel(at: $0).w > 0 }
        }
        let corner = composite.pixel(at: .zero)
        return edges(in: doc.bounds) { composite.pixel(at: $0) != corner }
    }

    /// The smallest rectangle with everything in `area` that `isContent` accepts. It reads inward from each edge on every
    /// core, so an image pays for its margins and not for its content.
    static func edges(in area: IntRect, _ isContent: @Sendable (IntPoint) -> Bool) -> IntRect? {
        guard !area.isEmpty,
              let top = firstRow(area.minY..<area.maxY, step: 1, in: area, isContent),
              let bottom = firstRow(area.minY..<area.maxY, step: -1, in: area, isContent) else { return nil }
        // The nearest content to each side so far. A row stops there, whichever core found it.
        let left = Atomic(area.maxX), right = Atomic(area.minX - 1)
        DispatchQueue.concurrentPerform(iterations: bottom - top + 1) { i in
            let y = top + i
            var x = area.minX
            while x < left.load(ordering: .relaxed) {
                if isContent(IntPoint(x: x, y: y)) { left.min(x, ordering: .relaxed); break }
                x += 1
            }
            x = area.maxX - 1
            while x > right.load(ordering: .relaxed) {
                if isContent(IntPoint(x: x, y: y)) { right.max(x, ordering: .relaxed); break }
                x -= 1
            }
        }
        let x0 = left.load(ordering: .relaxed), x1 = right.load(ordering: .relaxed)
        return IntRect(x: x0, y: top, width: x1 - x0 + 1, height: bottom - top + 1)
    }

    /// The first row with content, from the start of `rows` or, with a step of -1, from their end.
    private static func firstRow(_ rows: Range<Int>, step: Int, in area: IntRect, _ isContent: @Sendable (IntPoint) -> Bool) -> Int? {
        let batch = ProcessInfo.processInfo.activeProcessorCount * 2
        for start in stride(from: 0, to: rows.count, by: batch) {
            let count = min(batch, rows.count - start)
            let first = Atomic(Int.max)
            DispatchQueue.concurrentPerform(iterations: count) { i in
                let y = step > 0 ? rows.lowerBound + start + i : rows.upperBound - 1 - start - i
                for x in area.minX..<area.maxX {
                    if first.load(ordering: .relaxed) < i { return }
                    if isContent(IntPoint(x: x, y: y)) { first.min(i, ordering: .relaxed); return }
                }
            }
            let i = first.load(ordering: .relaxed)
            if i < count { return step > 0 ? rows.lowerBound + start + i : rows.upperBound - 1 - start - i }
        }
        return nil
    }

    static func flatten(_ doc: Document) -> PixelBuffer {
        let composite = CPUComposite(doc)
        let size = doc.size
        var output = PixelBuffer(size: size)
        let bands = max(1, min(ProcessInfo.processInfo.activeProcessorCount, size.height, size.area / 64_000))
        output.data.withUnsafeMutableBufferPointer { buffer in
            // Each synchronous job owns a disjoint range of rows for the duration of the loan.
            nonisolated(unsafe) let pixels = buffer
            DispatchQueue.concurrentPerform(iterations: bands) { band in
                let rows = size.height * band / bands..<size.height * (band + 1) / bands
                for y in rows {
                    for x in 0..<size.width {
                        let color = composite.pixel(at: IntPoint(x: x, y: y))
                        let i = (y * size.width + x) * 4
                        for c in 0..<4 { pixels[i + c] = Float16(color[c]) }
                    }
                }
            }
        }
        return output
    }
}
