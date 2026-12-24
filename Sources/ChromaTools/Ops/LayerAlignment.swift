import ChromaCore
import CoreGraphics
import Foundation

/// Plans and applies whole-layer placement without changing the pixel selection.
public enum LayerAlignment {
    /// The document axis along which to distribute the gaps between layers.
    public enum Axis: Sendable { case horizontal, vertical }

    /// The edge or center line to align or distribute.
    public enum Anchor: CaseIterable, Sendable {
        case left, horizontalCenter, right, top, verticalCenter, bottom

        fileprivate var axis: Axis {
            switch self {
            case .left, .horizontalCenter, .right: .horizontal
            case .top, .verticalCenter, .bottom: .vertical
            }
        }

        fileprivate func inset(in extent: CGFloat) -> CGFloat {
            switch self {
            case .left, .top: 0
            case .horizontalCenter, .verticalCenter: extent / 2
            case .right, .bottom: extent
            }
        }
    }

    /// Distribute spaces anchor lines evenly. Spacing equalizes the gaps between content bounds.
    public enum Operation: Hashable, Sendable {
        case align(Anchor)
        case distribute(Anchor)
        case spacing(Axis)

        fileprivate func minimumCount(_ reference: AlignReference, hasPixelSelection: Bool) -> Int {
            switch self {
            case .align: reference == .canvas || hasPixelSelection ? 1 : 2
            case .distribute, .spacing: reference == .canvas ? 2 : 3
            }
        }
    }

    /// Command enablement from the layer tree at the last committed structural change.
    public struct Availability: Equatable, Sendable {
        private let hasPixelSelection: Bool
        private let layerCount: Int
        private let hasMovableLayer: Bool

        /// Checks for nonempty content without measuring raster bounds.
        public init(in document: Document) {
            let subjects = LayerAlignment.subjects(in: document, measurePixels: false)
            self.init(document, subjects: subjects)
        }

        fileprivate init(_ document: Document, subjects: [Subject]) {
            hasPixelSelection = document.selection?.bounds != nil
            layerCount = min(subjects.count, 3)
            hasMovableLayer = subjects.contains { !$0.isLocked }
        }

        /// The reason the operation cannot run, or nil when the selected layers qualify.
        public func reason(for operation: Operation, reference: AlignReference) -> String? {
            if layerCount == 0 { return "Select a layer with movable content." }
            if !hasMovableLayer { return "The selected layers have locked positions." }
            let minimum = operation.minimumCount(reference, hasPixelSelection: hasPixelSelection)
            if layerCount < minimum { return "Select at least \(minimum) layers with content." }
            return nil
        }
    }

    /// Exact offsets in document pixels, omitting locked layers and zero moves.
    /// Throws when the document or selection does not support the operation.
    public static func offsets(for operation: Operation, reference: AlignReference,
                               in document: Document) throws -> [LayerID: IntPoint] {
        let subjects = subjects(in: document, measurePixels: true)
        if let reason = Availability(document, subjects: subjects).reason(for: operation, reference: reference) {
            throw Refusal(reason)
        }

        let firstBoard = subjects.first?.board
        let sharedBoard = subjects.allSatisfy { $0.board == firstBoard } ? firstBoard : nil
        let fixedBounds = reference == .canvas
            ? (sharedBoard?.rect ?? document.bounds).cgRect
            : document.selection?.bounds?.cgRect
        let union = subjects.reduce(CGRect.null) { $0.union($1.bounds) }

        let axis: Axis
        let travels: [(Subject, CGFloat)]
        switch operation {
        case .align(let anchor):
            axis = anchor.axis
            let target = axis.position(of: fixedBounds ?? union, at: anchor)
            travels = subjects.map { ($0, target - axis.position(of: $0.bounds, at: anchor)) }
        case .distribute(let anchor):
            axis = anchor.axis
            travels = distribute(subjects, anchor: anchor, in: fixedBounds)
        case .spacing(let direction):
            axis = direction
            travels = distributeSpacing(subjects, axis: axis, in: fixedBounds ?? union)
        }

        var offsets: [LayerID: IntPoint] = [:]
        for (subject, travel) in travels where !subject.isLocked {
            // Ties always round toward the increasing coordinate, so reapplying a half-pixel
            // alignment does not bounce between two positions.
            guard let distance = Int(exactly: floor(travel + 0.5)) else { continue }
            var offset = axis == .horizontal ? IntPoint(x: distance, y: 0) : IntPoint(x: 0, y: distance)
            if let board = subject.artboard {
                offset = ArtboardTools.travel(offset, for: board.rect, in: document.bounds)
            }
            if offset != .zero { offsets[subject.id] = offset }
        }
        return offsets
    }

    /// Applies one operation through the same integral translation helpers as Move.
    /// Throws if validation fails or no layer needs to move, so a caller can skip the history step.
    public static func apply(_ operation: Operation, reference: AlignReference, to document: inout Document) throws {
        let offsets = try offsets(for: operation, reference: reference, in: document)
        guard !offsets.isEmpty else { throw Refusal("No unlocked layers need to move.") }

        let colorSpace = document.colorSpace
        let format = document.pixelFormat
        func translate(_ layer: inout Layer, by delta: IntPoint) {
            if layer.artboard != nil {
                ArtboardTools.translate(&layer, by: delta)
            } else {
                VectorGeometry.translate(&layer, by: delta, colorSpace: colorSpace, format: format, linkedMasksOnly: true)
                layer.withChildren { children in
                    for index in children.indices { translate(&children[index], by: delta) }
                }
            }
        }
        for (id, delta) in offsets {
            document.updateLayer(id) { translate(&$0, by: delta) }
        }
    }

    private struct Refusal: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    fileprivate struct Subject {
        let id: LayerID
        let bounds: CGRect
        let isLocked: Bool
        let board: ContainingBoard?
        let artboard: Artboard?
    }

    fileprivate struct ContainingBoard: Equatable {
        let id: LayerID
        let rect: IntRect
    }

    private static func subjects(in document: Document, measurePixels: Bool) -> [Subject] {
        var selected = document.selectedLayerIDs
        if selected.isEmpty, let id = document.activeLayerID { selected.insert(id) }
        var result: [Subject] = []
        func visit(_ layers: [Layer], board: ContainingBoard?, parentLocked: Bool) {
            for layer in layers {
                guard !selected.isEmpty else { return }
                let locked = parentLocked || layer.locks.contains(.position)
                if selected.remove(layer.id) != nil {
                    if let bounds = bounds(of: layer, measurePixels: measurePixels) {
                        result.append(Subject(id: layer.id, bounds: bounds,
                                              isLocked: locked || hasLockedDescendant(layer),
                                              board: board, artboard: layer.artboard))
                    }
                } else if let children = layer.children {
                    let containing = layer.artboard.map { ContainingBoard(id: layer.id, rect: $0.rect) }
                    visit(children, board: containing ?? board, parentLocked: locked)
                }
            }
        }
        visit(document.layers, board: nil, parentLocked: false)
        return result
    }

    private static func hasLockedDescendant(_ layer: Layer) -> Bool {
        layer.children?.contains { $0.locks.contains(.position) || hasLockedDescendant($0) } == true
    }

    private static func bounds(of layer: Layer, measurePixels: Bool) -> CGRect? {
        let rect: CGRect?
        switch layer.content {
        case .pixels(let raster):
            if !measurePixels {
                // Enablement needs only presence; the click measures the native alpha bounds.
                return raster.surface.tiles.values.contains { !$0.isFullyTransparent }
                    ? CGRect(x: 0, y: 0, width: 1, height: 1) : nil
            }
            rect = raster.contentBounds()?.cgRect
        case .shape(var shape, _):
            if shape.fill?.a == 0 { shape.fill = nil }
            if shape.stroke?.a == 0 { shape.stroke = nil }
            rect = ShapeRenderer.inkBounds(of: shape)
        case .text(let text, _):
            guard text.hasVisibleCharacterColor, !text.string.allSatisfy(\.isWhitespace) else { return nil }
            rect = TextRenderer.framePath(of: text).boundingBoxOfPath
        case .group(let group):
            if let board = group.artboard { return board.rect.cgRect }
            if !measurePixels {
                // A lazy compactMap followed by first can evaluate a match twice per
                // ancestor. Visit each child once when enabling commands on Open.
                for child in group.children {
                    if let hit = bounds(of: child, measurePixels: false) { return hit }
                }
                return nil
            }
            rect = group.children.reduce(CGRect.null) { union, child in
                bounds(of: child, measurePixels: true).map { union.union($0) } ?? union
            }
        case .inks(let raster):
            if !measurePixels {
                return raster.tiles.values.contains { $0.hasCoverage }
                    ? CGRect(x: 0, y: 0, width: 1, height: 1) : nil
            }
            rect = RasterAlphaBounds.bounds(in: raster.tiles, at: raster.offset) { $0.opaqueBounds() }?.cgRect
        case .adjustment, .solidColor, .gradientFill, .patternFill:
            // Adjustments and fills have no position.
            return nil
        }
        guard let rect, !rect.isEmpty, rect.minX.isFinite, rect.maxX.isFinite,
              rect.minY.isFinite, rect.maxY.isFinite else { return nil }
        return rect
    }

    private static func distribute(_ subjects: [Subject], anchor: Anchor, in bounds: CGRect?) -> [(Subject, CGFloat)] {
        let axis = anchor.axis
        let sorted = subjects.map { ($0, axis.position(of: $0.bounds, at: anchor)) }.sorted { $0.1 < $1.1 }
        guard let first = sorted.first, let last = sorted.last else { return [] }
        let start = bounds.map { axis.start(of: $0) + anchor.inset(in: axis.extent(of: first.0.bounds)) } ?? first.1
        let end = bounds.map { axis.end(of: $0) - axis.extent(of: last.0.bounds) + anchor.inset(in: axis.extent(of: last.0.bounds)) }
            ?? last.1
        let step = (end - start) / CGFloat(sorted.count - 1)
        return sorted.enumerated().map { index, item in (item.0, start + CGFloat(index) * step - item.1) }
    }

    private static func distributeSpacing(_ subjects: [Subject], axis: Axis, in bounds: CGRect) -> [(Subject, CGFloat)] {
        let sorted = subjects.sorted { axis.start(of: $0.bounds) < axis.start(of: $1.bounds) }
        let totalExtent = sorted.reduce(CGFloat.zero) { $0 + axis.extent(of: $1.bounds) }
        let gap = (axis.extent(of: bounds) - totalExtent) / CGFloat(sorted.count - 1)
        var cursor = axis.start(of: bounds)
        return sorted.map { subject in
            let travel = cursor - axis.start(of: subject.bounds)
            cursor += axis.extent(of: subject.bounds) + gap
            return (subject, travel)
        }
    }
}

private extension LayerAlignment.Axis {
    func start(of bounds: CGRect) -> CGFloat { self == .horizontal ? bounds.minX : bounds.minY }
    func end(of bounds: CGRect) -> CGFloat { self == .horizontal ? bounds.maxX : bounds.maxY }
    func extent(of bounds: CGRect) -> CGFloat { self == .horizontal ? bounds.width : bounds.height }

    func position(of bounds: CGRect, at anchor: LayerAlignment.Anchor) -> CGFloat {
        start(of: bounds) + anchor.inset(in: extent(of: bounds))
    }
}
