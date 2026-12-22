// Size rules that New Document, Image Size and Canvas Size share.
import ChromaCore
import Foundation

/// Keeps a physical size while its resolution changes: the pixels follow, always from the size as it was entered.
/// A Resolution field applies each number as it is typed, so 300 also passes through 3 and 30. Scaling each result again
/// would round or clamp a size that no one asked for into the next one. A size in pixels keeps its pixels.
struct ResolutionScaling {
    private struct Size: Equatable {
        var width, height, resolution: Double
    }
    private var entered: Size?
    /// What the last change gave the dialog. Any other size or resolution means that something else set it.
    private var result: Size?

    /// Image Size also shows sizes that it refuses. Scaled again and again, a side would stop fitting an integer.
    private static let largestSide = 1e12

    /// The size `width` × `height` pixels at `old` takes at `new`. `fit` makes each side one that the dialog can keep.
    mutating func size(_ width: Double, _ height: Double, from old: Double, to new: Double, unit: LengthUnit,
                       fit: (Double) -> Double) -> (Double, Double) {
        guard unit.isPhysical, old > 0 else { return (width, height) }
        let now = Size(width: width, height: height, resolution: old)
        if result != now || entered == nil { entered = now }
        let start = entered ?? now, scale = new / start.resolution
        let scaled = Size(width: fit(min(start.width * scale, Self.largestSide)),
                          height: fit(min(start.height * scale, Self.largestSide)), resolution: new)
        result = scaled
        return (scaled.width, scaled.height)
    }
}

/// The sizes that New Document, Image Size and Canvas Size may give a document.
enum DocumentSizeLimit {
    struct Refusal: LocalizedError { var errorDescription: String? }

    /// Why a document can't have `size` (nil: it can). One flat copy of its pixels has to fit in `memory`, because
    /// resampling, flattening and most exports make one. A document that is already over a limit may keep its size or
    /// get smaller.
    static func reason(_ size: IntSize, bytesPerPixel: Int, from current: IntSize = .zero,
                       memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String? {
        guard size.width > 0, size.height > 0 else { return "The document must be at least 1 pixel each way." }
        let side = Int(maxDocumentSide)
        guard size.width <= max(side, current.width), size.height <= max(side, current.height) else {
            return "The document can be at most \(side.formatted()) pixels each way."
        }
        let area = size.width.multipliedReportingOverflow(by: size.height)
        if !area.overflow, area.partialValue <= current.width * current.height { return nil }
        let bytes = area.partialValue.multipliedReportingOverflow(by: bytesPerPixel)
        guard !area.overflow, !bytes.overflow else { return "That size is too large for this Mac's memory." }
        guard UInt64(bytes.partialValue) > memory else { return nil }
        func text(_ count: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory) }
        return "That size needs \(text(UInt64(bytes.partialValue))) for its pixels. This Mac has \(text(memory)) of memory."
    }

    static func reason(_ size: IntSize, in document: Document) -> String? {
        reason(size, bytesPerPixel: document.bytesPerPixel, from: document.size)
    }

    static func reason(_ spec: NewDocumentSpec) -> String? {
        let depth = spec.colorMode.clampedDepth(spec.bitDepth)
        let bytes = spec.colorMode == .cmyk ? (depth == .sixteen ? CMYKFormat.cmyk16 : .cmyk8).bytesPerPixel
            : spec.colorMode.pixelFormat(for: depth).bytesPerPixel
        return reason(spec.size, bytesPerPixel: bytes)
    }
}

private extension CMYKFormat {
    /// Four inks and an alpha.
    var bytesPerPixel: Int { 5 * sampleBytes }
}

private extension Document {
    var bytesPerPixel: Int { inkFormat?.bytesPerPixel ?? pixelFormat.bytesPerPixel }
}
