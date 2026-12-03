// Snapping and smart-guide math, independent of any view.
import ChromaCore
import CoreGraphics
import Foundation

/// What the canvas draws for snapping: alignment lines and distance measurements, in document space.
public struct SnapFeedback: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public var from: CGPoint
        public var to: CGPoint
        public init(from: CGPoint, to: CGPoint) { self.from = from; self.to = to }
    }
    /// A gap between the moving object and a neighbor, with its length in document pixels.
    public struct Measurement: Sendable, Equatable {
        public var from: CGPoint
        public var to: CGPoint
        public var length: Double { from.distance(to: to) }
        public var label: String { "\(Int(length.rounded())) px" }
        public init(from: CGPoint, to: CGPoint) { self.from = from; self.to = to }
    }
    public var lines: [Line] = []
    public var measurements: [Measurement] = []
    public var isEmpty: Bool { lines.isEmpty && measurements.isEmpty }
    public init(lines: [Line] = [], measurements: [Measurement] = []) { self.lines = lines; self.measurements = measurements }
}

/// Tools that report snap feedback while dragging. The canvas asks the active tool for it with the overlay.
@MainActor
public protocol SnapFeedbackProviding: AnyObject {
    var snapFeedback: SnapFeedback? { get }
}

/// Snapping for one gesture: the targets are collected once (at mouse-down) from the document as it was,
/// then every drag event is a few comparisons.
///
/// Targets are vertical lines (x values) and horizontal lines (y values): the document's edges and center
/// lines, visible guides, and the edges and centers of other visible layers' content. The visible grid
/// supplies one arithmetic candidate per feature. A moving rectangle
/// offers its own edges and center; a dragged handle offers its point. The nearest pair within the
/// threshold (6 view points, so it feels the same at every zoom) wins on each axis independently.
public struct Snapper: Sendable {
    public enum Source: Sendable, Equatable { case document, guide, layer }

    public struct Target: Sendable, Equatable {
        public var value: CGFloat
        /// Extent along the other axis (for drawing the alignment line); nil = no extent of its own (guides).
        public var span: ClosedRange<CGFloat>?
        public var source: Source
    }

    public let settings: SnapSettings
    public let documentBounds: CGRect
    /// Vertical target lines (x positions).
    public let xs: [Target]
    /// Horizontal target lines (y positions).
    public let ys: [Target]
    /// Other layers' content bounds, for distance measurements.
    public let boxes: [CGRect]
    private let gridSpacing: CGSize
    private let pixelAspect: CGFloat

    /// Alignment closer than this (document px) counts as aligned when drawing smart guides.
    static let alignedTolerance: CGFloat = 0.51

    @MainActor
    public init(document: Document, settings: SnapSettings, excluding: Set<LayerID>, guidesVisible: Bool) {
        self.init(document: document, settings: settings, excluding: excluding, guidesVisible: guidesVisible, gridSpacing: .zero)
    }

    /// Collects alignment targets and accepts the visible grid intervals from the canvas.
    @MainActor
    public init(document: Document, settings: SnapSettings, excluding: Set<LayerID>, guidesVisible: Bool, gridSpacing: CGSize) {
        self.settings = settings
        self.gridSpacing = settings.toGrid ? gridSpacing : .zero
        pixelAspect = document.pixelAspectRatio.ratio
        let doc = document.bounds.cgRect
        documentBounds = doc
        var xs: [Target] = [], ys: [Target] = []
        var boxes: [CGRect] = []
        if settings.toDocumentBounds {
            for x in [doc.minX, doc.midX, doc.maxX] { xs.append(Target(value: x, span: doc.minY...doc.maxY, source: .document)) }
            for y in [doc.minY, doc.midY, doc.maxY] { ys.append(Target(value: y, span: doc.minX...doc.maxX, source: .document)) }
        }
        if settings.toGuides, guidesVisible {
            for g in document.guides {
                let t = Target(value: g.position, span: nil, source: .guide)
                if g.orientation == .vertical { xs.append(t) } else { ys.append(t) }
            }
        }
        if settings.toLayers {
            let docInt = document.bounds
            func walk(_ layers: [Layer], parentHidden: Bool, parentExcluded: Bool) {
                for (i, layer) in layers.enumerated() {
                    let hidden = parentHidden || !MoveTargeting.isDrawn(layer)
                        || (layer.isClippingMask && MoveTargeting.base(below: i, in: layers).map { !MoveTargeting.showsClippedLayers($0) } == true)
                    let excluded = parentExcluded || excluding.contains(layer.id)
                    if let children = layer.children {
                        walk(children, parentHidden: hidden, parentExcluded: excluded)
                        continue
                    }
                    guard !hidden, !excluded,
                          let r = SnapBoundsCache.bounds(of: layer, documentBounds: docInt), !r.isEmpty else { continue }
                    // A layer that only fills the canvas adds nothing the document bounds don't.
                    if settings.toDocumentBounds, r == doc { continue }
                    boxes.append(r)
                    for x in [r.minX, r.midX, r.maxX] { xs.append(Target(value: x, span: r.minY...r.maxY, source: .layer)) }
                    for y in [r.minY, r.midY, r.maxY] { ys.append(Target(value: y, span: r.minX...r.maxX, source: .layer)) }
                }
            }
            walk(document.layers, parentHidden: false, parentExcluded: false)
        }
        self.xs = xs
        self.ys = ys
        self.boxes = boxes
    }

    /// Threshold in document pixels at `zoom`.
    public static func threshold(zoom: Double) -> CGFloat { SnapSettings.threshold / CGFloat(max(zoom, 1e-6)) }

    // MARK: Snapping

    /// The offset that moves `rect` onto the nearest targets (zero on an axis with nothing in reach).
    public func offset(for rect: CGRect, zoom: Double) -> CGPoint {
        guard settings.isEnabled else { return .zero }
        let t = Self.threshold(zoom: zoom)
        return CGPoint(x: Self.best([rect.minX, rect.midX, rect.maxX], xs, t / pixelAspect,
                                    gridStep: gridSpacing.width, length: documentBounds.width) ?? 0,
                       y: Self.best([rect.minY, rect.midY, rect.maxY], ys, t,
                                    gridStep: gridSpacing.height, length: documentBounds.height) ?? 0)
    }

    /// `point` moved onto the nearest target on each axis in `axes`.
    public func snap(_ point: CGPoint, zoom: Double, x snapX: Bool = true, y snapY: Bool = true) -> CGPoint {
        CGPoint(x: snapX ? coordinate(point.x, for: .vertical, zoom: zoom) ?? point.x : point.x,
                y: snapY ? coordinate(point.y, for: .horizontal, zoom: zoom) ?? point.y : point.y)
    }

    /// A snapped guide coordinate, including an exact hit, or nil when no target is within reach.
    public func coordinate(_ position: CGFloat, for orientation: Guide.Orientation, zoom: Double) -> CGFloat? {
        guard settings.isEnabled else { return nil }
        let t = Self.threshold(zoom: zoom)
        let offset = orientation == .vertical
            ? Self.best([position], xs, t / pixelAspect, gridStep: gridSpacing.width, length: documentBounds.width)
            : Self.best([position], ys, t, gridStep: gridSpacing.height, length: documentBounds.height)
        return offset.map { position + $0 }
    }

    /// Smallest `target − feature` within `threshold`, or nil. Real targets win ties with gridlines.
    private static func best(_ features: [CGFloat], _ targets: [Target], _ threshold: CGFloat,
                             gridStep: CGFloat, length: CGFloat) -> CGFloat? {
        var best: CGFloat?
        for f in features {
            for target in targets {
                let d = target.value - f
                if abs(d) <= threshold, abs(d) < abs(best ?? .infinity) { best = d }
            }
        }
        if gridStep.isFinite, gridStep > 0 {
            let lastLine = (length / gridStep + 1e-9).rounded(.down)
            for f in features {
                let index = clamp((f / gridStep).rounded(), 0, lastLine)
                let d = index * gridStep - f
                if abs(d) <= threshold, abs(d) < abs(best ?? .infinity) { best = d }
            }
        }
        return best
    }

    // MARK: Smart guides

    /// Alignment lines for a rectangle at its final position, plus the distances to its nearest neighbors.
    public func feedback(for rect: CGRect) -> SnapFeedback {
        guard settings.showsSmartGuides, !rect.isNull else { return SnapFeedback() }
        var out = SnapFeedback()
        out.lines = alignmentLines(xFeatures: [rect.minX, rect.midX, rect.maxX], yFeatures: [rect.minY, rect.midY, rect.maxY],
                                   extentX: rect.minX...rect.maxX, extentY: rect.minY...rect.maxY)
        out.measurements = measurements(for: rect)
        return out
    }

    /// Alignment lines through a dragged point (handles, marquee corners).
    public func feedback(forPoint p: CGPoint, x useX: Bool = true, y useY: Bool = true) -> SnapFeedback {
        guard settings.showsSmartGuides else { return SnapFeedback() }
        return SnapFeedback(lines: alignmentLines(xFeatures: useX ? [p.x] : [], yFeatures: useY ? [p.y] : [],
                                                  extentX: p.x...p.x, extentY: p.y...p.y))
    }

    private func alignmentLines(xFeatures: [CGFloat], yFeatures: [CGFloat],
                                extentX: ClosedRange<CGFloat>, extentY: ClosedRange<CGFloat>) -> [SnapFeedback.Line] {
        var lines: [SnapFeedback.Line] = []
        var seenX = Set<CGFloat>(), seenY = Set<CGFloat>()
        for f in xFeatures {
            // One line per aligned position, spanning the moving object and everything aligned there.
            let hits = xs.filter { abs($0.value - f) <= Self.alignedTolerance }
            guard let value = hits.first?.value, seenX.insert(value).inserted else { continue }
            var span = extentY
            for h in hits { if let s = h.span { span = min(span.lowerBound, s.lowerBound)...max(span.upperBound, s.upperBound) } }
            lines.append(SnapFeedback.Line(from: CGPoint(x: value, y: span.lowerBound), to: CGPoint(x: value, y: span.upperBound)))
        }
        for f in yFeatures {
            let hits = ys.filter { abs($0.value - f) <= Self.alignedTolerance }
            guard let value = hits.first?.value, seenY.insert(value).inserted else { continue }
            var span = extentX
            for h in hits { if let s = h.span { span = min(span.lowerBound, s.lowerBound)...max(span.upperBound, s.upperBound) } }
            lines.append(SnapFeedback.Line(from: CGPoint(x: span.lowerBound, y: value), to: CGPoint(x: span.upperBound, y: value)))
        }
        return lines
    }

    /// Gaps to the nearest neighbor on each side that overlaps the rectangle on the other axis
    /// (smart-guide measurements).
    func measurements(for rect: CGRect) -> [SnapFeedback.Measurement] {
        var right: (gap: CGFloat, box: CGRect)?, left: (gap: CGFloat, box: CGRect)?
        var below: (gap: CGFloat, box: CGRect)?, above: (gap: CGFloat, box: CGRect)?
        for b in boxes {
            let overlapY = min(rect.maxY, b.maxY) - max(rect.minY, b.minY)
            let overlapX = min(rect.maxX, b.maxX) - max(rect.minX, b.minX)
            if overlapY > 0 {
                let r = b.minX - rect.maxX, l = rect.minX - b.maxX
                if r >= 0.5, r < (right?.gap ?? .infinity) { right = (r, b) }
                if l >= 0.5, l < (left?.gap ?? .infinity) { left = (l, b) }
            }
            if overlapX > 0 {
                let d = b.minY - rect.maxY, u = rect.minY - b.maxY
                if d >= 0.5, d < (below?.gap ?? .infinity) { below = (d, b) }
                if u >= 0.5, u < (above?.gap ?? .infinity) { above = (u, b) }
            }
        }
        func midY(_ b: CGRect) -> CGFloat { (max(rect.minY, b.minY) + min(rect.maxY, b.maxY)) / 2 }
        func midX(_ b: CGRect) -> CGFloat { (max(rect.minX, b.minX) + min(rect.maxX, b.maxX)) / 2 }
        var out: [SnapFeedback.Measurement] = []
        if let l = left { out.append(.init(from: CGPoint(x: l.box.maxX, y: midY(l.box)), to: CGPoint(x: rect.minX, y: midY(l.box)))) }
        if let r = right { out.append(.init(from: CGPoint(x: rect.maxX, y: midY(r.box)), to: CGPoint(x: r.box.minX, y: midY(r.box)))) }
        if let u = above { out.append(.init(from: CGPoint(x: midX(u.box), y: u.box.maxY), to: CGPoint(x: midX(u.box), y: rect.minY))) }
        if let d = below { out.append(.init(from: CGPoint(x: midX(d.box), y: rect.maxY), to: CGPoint(x: midX(d.box), y: d.box.minY))) }
        return out
    }
}

/// Axis-aligned bounds of a set of points.
func boundingRect(_ points: [CGPoint]) -> CGRect {
    guard let first = points.first else { return .null }
    var r = CGRect(origin: first, size: .zero)
    for p in points.dropFirst() { r = r.union(CGRect(origin: p, size: .zero)) }
    return r
}
