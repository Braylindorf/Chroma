import ChromaCore
import Dispatch
import Foundation

/// Trim needs the visible pixels, including masks and opacity. ChromaTools has no ChromaRender dependency.
enum TrimComposite {
    /// Finds the trim rectangle before encoding, so tiny nonzero coverage and color differences
    /// survive the same CPU composite used by legacy Trim.
    static func exactBounds(_ doc: Document, transparent: Bool) -> IntRect? {
        let composite = CPUComposite(doc)
        let corner = transparent ? .zero : composite.pixel(at: .zero)
        var left = doc.size.width, top = doc.size.height, right = -1, bottom = -1
        for y in 0..<doc.size.height {
            for x in 0..<doc.size.width {
                let p = composite.pixel(at: IntPoint(x: x, y: y))
                guard transparent ? p.w > 0 : p != corner else { continue }
                left = min(left, x)
                top = min(top, y)
                right = max(right, x)
                bottom = max(bottom, y)
            }
        }
        guard right >= left else { return nil }
        return IntRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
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
