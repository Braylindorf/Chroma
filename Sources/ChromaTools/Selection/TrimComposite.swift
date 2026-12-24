import ChromaCore
import Dispatch
import Foundation
import Synchronization

/// Trim needs the visible pixels, including masks and opacity. ChromaTools has no ChromaRender dependency.
enum TrimComposite {
    /// Sample the edges directly. Flattening a sparse canvas can require hundreds of GiB.
    /// Preserve the previous PixelBuffer comparisons for ordinary documents, and
    /// compare the unrounded composite for exact 16-bit rasters and word masks.
    static func bounds(_ doc: Document, transparent: Bool, serial: Bool) -> IntRect? {
        let composite = CPUComposite(doc)
        let exact = doc.exact16BitEditingUnavailableReason != nil
        let covered = composite.coveredBounds(in: doc.bounds)
        guard !covered.isEmpty else { return nil }
        if transparent {
            return edges(in: covered, serial: serial) { point in
                let alpha = composite.pixel(at: point).w
                return exact ? alpha > 0 : Float16(alpha) != 0
            }
        }
        let corner = composite.pixel(at: .zero)
        let area = corner == .zero ? covered : doc.bounds
        if exact { return edges(in: area, serial: serial) { composite.pixel(at: $0) != corner } }
        let rounded = SIMD4<Float16>(corner)
        return edges(in: area, serial: serial) { SIMD4<Float16>(composite.pixel(at: $0)) != rounded }
    }

    private static func scan(_ count: Int, serial: Bool, _ body: @Sendable (Int) -> Void) {
        if serial {
            for i in 0..<count { body(i) }
        } else {
            DispatchQueue.concurrentPerform(iterations: count, execute: body)
        }
    }

    /// The smallest rectangle with everything in `area` that `isContent` accepts. It reads inward from each edge on every
    /// core, so an image pays for its margins and not for its content.
    static func edges(in area: IntRect, serial: Bool = false, _ isContent: @Sendable (IntPoint) -> Bool) -> IntRect? {
        guard !area.isEmpty,
              let top = firstRow(area.minY..<area.maxY, step: 1, in: area, serial: serial, isContent),
              let bottom = firstRow(area.minY..<area.maxY, step: -1, in: area, serial: serial, isContent) else { return nil }
        // The nearest content to each side so far. A row stops there, whichever core found it.
        let left = Atomic(area.maxX), right = Atomic(area.minX - 1)
        scan(bottom - top + 1, serial: serial) { i in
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
    private static func firstRow(_ rows: Range<Int>, step: Int, in area: IntRect, serial: Bool,
                                 _ isContent: @Sendable (IntPoint) -> Bool) -> Int? {
        let batch = serial ? 1 : ProcessInfo.processInfo.activeProcessorCount * 2
        for start in stride(from: 0, to: rows.count, by: batch) {
            let count = min(batch, rows.count - start)
            let first = Atomic(Int.max)
            scan(count, serial: serial) { i in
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
