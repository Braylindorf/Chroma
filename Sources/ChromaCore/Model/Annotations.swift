import CoreGraphics
import Foundation

/// A Color Sampler point (numbered, read out in the Info panel). Document data: saved in
/// `.chroma`, carried through geometry operations and changed one history step at a time.
public struct ColorSampler: Codable, Sendable, Hashable, Identifiable {
    /// The most samplers a document holds.
    public static let limit = 10

    public var id: UUID
    /// Document position. Samplers sit on pixel centers (`x.5`), so the sampled pixel is `pixel`.
    public var x: Double
    public var y: Double

    public init(id: UUID = UUID(), at point: CGPoint) {
        self.id = id
        x = Double(point.x)
        y = Double(point.y)
    }

    public var location: CGPoint { CGPoint(x: x, y: y) }
    /// The pixel the sampler reads (the center of a `sampleSize` square).
    public var pixel: IntPoint { IntPoint(x: Int(x.rounded(.down)), y: Int(y.rounded(.down))) }

    /// The pixel center under a document point.
    public static func snapped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x.rounded(.down) + 0.5, y: point.y.rounded(.down) + 0.5)
    }
}

/// A user slice (Slice tool): a canvas rectangle exported as its own image by File ▸ Export ▸ Export Slices.
/// `Document.slices` is in stacking order: a later slice sits on top of an earlier one it overlaps.
public struct Slice: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    /// Document pixels, inside the canvas.
    public var rect: IntRect
    /// The export name; nil uses the slice's number.
    public var name: String?

    public init(id: UUID = UUID(), rect: IntRect, name: String? = nil) {
        self.id = id
        self.rect = rect
        self.name = name
    }

    /// Slice numbering: ordered top to bottom, then left to right (ties keep stacking order),
    /// numbered from 1. Overlapping slices still get distinct numbers.
    public static func numbers(_ slices: [Slice]) -> [UUID: Int] {
        let ordered = slices.indices.sorted { a, b in
            let ra = slices[a].rect, rb = slices[b].rect
            if ra.y != rb.y { return ra.y < rb.y }
            if ra.x != rb.x { return ra.x < rb.x }
            return a < b
        }
        var out: [UUID: Int] = [:]
        for (n, i) in ordered.enumerated() { out[slices[i].id] = n + 1 }
        return out
    }

    /// The slices in number order.
    public static func ordered(_ slices: [Slice]) -> [Slice] {
        let numbers = numbers(slices)
        return slices.sorted { (numbers[$0.id] ?? 0) < (numbers[$1.id] ?? 0) }
    }

    /// The default export name for slice `number` ("03").
    public static func defaultName(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
}

public extension Document {
    /// The topmost slice containing a document point.
    func slice(at point: CGPoint) -> Slice? {
        slices.last { $0.rect.cgRect.contains(point) }
    }

    /// Maps paths, samplers and slices through a geometry change already applied to the canvas (crop, canvas size,
    /// image size, rotate, flip). A sampler that leaves the canvas is removed; a slice becomes the pixel
    /// bounds of its mapped corners, clipped to the canvas, and is removed when nothing of it is left.
    mutating func mapAnnotations(by transform: CGAffineTransform) {
        workPath = workPath?.applying(transform)
        paths = paths.map { $0.applying(transform) }
        let canvas = bounds.cgRect
        colorSamplers = colorSamplers.compactMap { sampler in
            let p = sampler.location.applying(transform)
            guard p.x.isFinite, p.y.isFinite, canvas.contains(p) else { return nil }
            var out = sampler
            let snapped = ColorSampler.snapped(p)
            out.x = snapped.x
            out.y = snapped.y
            return out
        }
        slices = slices.compactMap { slice in
            let r = slice.rect.cgRect
            let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                           CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { $0.applying(transform) }
            guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
                  let minX = corners.map(\.x).min(), let maxX = corners.map(\.x).max(),
                  let minY = corners.map(\.y).min(), let maxY = corners.map(\.y).max() else { return nil }
            let x0 = Int(minX.rounded()), y0 = Int(minY.rounded())
            let mapped = IntRect(x: x0, y: y0, width: Int(maxX.rounded()) - x0, height: Int(maxY.rounded()) - y0)
                .intersection(bounds)
            guard !mapped.isEmpty else { return nil }
            var out = slice
            out.rect = mapped
            return out
        }
    }

    /// Keeps only samplers and slices a document can hold: finite samplers on the canvas (at most
    /// `ColorSampler.limit`) and non-empty slices clipped to the canvas. Used when reading files.
    mutating func validateAnnotations() {
        let canvas = bounds.cgRect
        colorSamplers = Array(colorSamplers.filter {
            $0.x.isFinite && $0.y.isFinite && canvas.contains($0.location)
        }.prefix(ColorSampler.limit))
        slices = slices.compactMap { slice in
            guard slice.rect.fitsTileGrid else { return nil }
            let clipped = slice.rect.intersection(bounds)
            guard !clipped.isEmpty else { return nil }
            var out = slice
            out.rect = clipped
            return out
        }
    }
}
