import Foundation

/// A borrowed, full-width range of premultiplied floating-point RGBA rows in document order.
/// The pixels are valid only for the duration of the source's callback.
public struct CompositeBand {
    public let rows: Range<Int>
    public let bytesPerRow: Int
    public let pixels: UnsafeRawBufferPointer
    package var format: PixelFormat = .rgba16f

    public init(rows: Range<Int>, bytesPerRow: Int, pixels: UnsafeRawBufferPointer) {
        self.rows = rows
        self.bytesPerRow = bytesPerRow
        self.pixels = pixels
    }

    /// The first component of a row, addressed in document coordinates.
    public func row(_ y: Int) -> UnsafePointer<Float16> {
        precondition(rows.contains(y) && format == .rgba16f)
        return (pixels.baseAddress! + (y - rows.lowerBound) * bytesPerRow).assumingMemoryBound(to: Float16.self)
    }

    /// Reads at the precision supplied by the compositor.
    @inline(__always)
    package func pixel(x: Int, y: Int) -> SIMD4<Float> {
        let address = pixels.baseAddress! + (y - rows.lowerBound) * bytesPerRow
        return PixelConversion.read(address, at: x, format: format)
    }

    /// Whether every alpha compares as opaque under the PSD composite convention.
    public func isOpaque(width: Int) -> Bool {
        for y in rows {
            if format == .rgba16f {
                let pixels = row(y)
                for x in 0..<width where pixels[4 * x + 3] < 1 { return false }
            } else {
                for x in 0..<width where pixel(x: x, y: y).w < 1 { return false }
            }
        }
        return true
    }
}

/// A synchronous, serially consumed snapshot of a document's visible composite.
/// Reads may be random access. A source can prefetch the next band while consuming this one.
public protocol CompositeBandSource: AnyObject {
    var size: IntSize { get }
    /// A small composite already held in memory. Reading this property never renders the image.
    var materializedPixels: PixelBuffer? { get }
    /// Provides a band from a fixed partition of the image into non-overlapping row ranges.
    /// Call `consume` exactly once on success for any row in `0..<size.height`.
    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws
}

public extension CompositeBandSource {
    var materializedPixels: PixelBuffer? { nil }
}
