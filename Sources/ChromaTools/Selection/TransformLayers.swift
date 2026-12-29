import ChromaCore
import CoreGraphics

struct TransformRefusal: Error {
    let reason: String

    init(_ reason: String) { self.reason = reason }

    static func projectiveType(_ name: String) -> Self {
        Self("Convert “\(name)” to a shape or rasterize it to use perspective.")
    }

    static func projectiveShape(_ name: String, _ failure: ShapeProjection.Failure) -> Self {
        switch failure {
        case .initialFill: Self("Rasterize “\(name)” to use perspective on a shape with an initial fill boundary.")
        case .horizon: Self("The perspective horizon crosses a control point of “\(name)”.")
        case .outlineLimit: Self("The projected outline of “\(name)” exceeds the supported shape limits.")
        }
    }

    static func warpedType(_ name: String) -> Self {
        Self("Convert “\(name)” to a shape or rasterize it to warp it.")
    }

    static func warpedShape(_ name: String, _ failure: WarpSurface.Failure) -> Self {
        switch failure {
        case .initialFill: Self("Rasterize “\(name)” to warp a shape with an initial fill boundary.")
        case .outside: Self("The outline of “\(name)” goes past the box, so it can’t be warped.")
        case .outlineLimit: Self("The bent outline of “\(name)” exceeds the supported shape limits.")
        }
    }

    static let warpHorizon = Self("The grid reaches the horizon of the perspective.")
    static let rasterOrMaskLimit = Self("The transform exceeds the supported raster or mask dimensions.")
}

/// Resolves the selection in stack order. Descendants inherit a group's selection, so selecting
/// both a group and a child produces one entry for that child.
struct TransformLayers {
    struct Member {
        let layer: Layer
        /// Hidden layers of a selected group come along and have no part in the box.
        let isShown: Bool
        let canvas: IntRect

        var id: LayerID { layer.id }
        var movesPattern: Bool {
            if case .patternFill(let fill) = layer.content { return fill.linkWithLayer }
            return false
        }
        var movesPatternOverlay: Bool { layer.style?.patternOverlay?.linkWithLayer == true }
        var isVector: Bool { layer.kind == .text || layer.kind == .shape }
        var projectiveRefusal: TransformRefusal? {
            switch layer.content {
            case .text: .projectiveType(layer.name)
            case .patternFill where movesPattern: TransformRefusal("Rasterize “\(layer.name)” to use perspective on its pattern.")
            case .shape(let shape, _) where shape.initialPathFillBounds != nil: .projectiveShape(layer.name, .initialFill)
            default: nil
            }
        }

        var warpRefusal: TransformRefusal? {
            switch layer.content {
            case .text: .warpedType(layer.name)
            case .patternFill where movesPattern: TransformRefusal("Rasterize “\(layer.name)” to warp its pattern.")
            case .shape(let shape, _) where shape.initialPathFillBounds != nil: .warpedShape(layer.name, .initialFill)
            default: nil
            }
        }

        /// Whether it can paint outside any box: a fill, an adjustment or a group with one.
        private var coversCanvas: Bool {
            func covers(_ layer: Layer) -> Bool {
                switch layer.kind {
                case .adjustment, .solidColor, .gradientFill, .patternFill: true
                default: layer.children?.contains(where: covers) == true
                }
            }
            return covers(layer)
        }

        /// Why the grid over `box` would lose a part of the layer. A bend says nothing about what is outside its grid.
        func warpRefusal(bounds: IntRect?, in box: IntRect) -> TransformRefusal? {
            if let bounds, box.intersection(bounds) != bounds {
                return TransformRefusal("“\(layer.name)” is hidden and goes past the box. Show it to warp it too.")
            }
            let reachable = WarpSurface.reachable(around: box.cgRect)
            if let outline = linkedVectorMask?.path, !outline.isEmpty {
                let around = outline.cgPath.boundingBoxOfPath
                if !around.isNull, !reachable.contains(around) {
                    return TransformRefusal("The vector mask of “\(layer.name)” goes past the box. Unlink it or make it smaller to warp the layer.")
                }
            }
            if coversCanvas, let mask = linkedMask, mask.hasContent(outside: reachable) {
                return TransformRefusal("The mask of “\(layer.name)” goes past the box. Unlink it or make it smaller to warp the layer.")
            }
            return nil
        }

        var linkedMask: LayerMask? { layer.mask?.isLinked == true ? layer.mask : nil }

        var linkedVectorMask: VectorMask? { layer.vectorMask?.isLinked == true ? layer.vectorMask : nil }
        var hasLinkedMask: Bool { linkedMask != nil || linkedVectorMask != nil }

        var canHaveBounds: Bool {
            isShown && (isVector || movesPattern || linkedMask?.bounds.isEmpty == false || linkedVectorMask?.bounds.isEmpty == false
                || layer.raster.map { !$0.surface.isEmpty || $0.declaredExtent?.isEmpty == false } == true
                || layer.inkRaster?.tiles.isEmpty == false)
        }

        func bounds(forCommand: Bool = false,
                    rasterBounds: (RasterContent) -> IntRect? = transformRasterBounds) -> IntRect? {
            if let bounds = transformBounds(layer, rasterBounds: rasterBounds) { return bounds }
            if movesPattern, !hasLinkedMask { return canvas }
            if forCommand {
                if let ink = layer.inkRaster?.losslessBounds() { return ink }
                if let raster = layer.raster, let allocated = raster.surface.allocatedBounds {
                    return allocated.offset(by: raster.offset)
                }
            }
            return nil
        }
    }

    let members: [Member]
    let selected: Set<LayerID>
    let selectionLayer: Layer?

    init(_ doc: Document, target: TransformTarget, selected explicit: Set<LayerID>? = nil,
         hardSelection: Bool? = nil) throws(TransformRefusal) {
        let selected = explicit ?? Self.selected(in: doc)
        let single = selected.count == 1 ? selected.first.flatMap(doc.layer) : nil
        let selectionLayer = target != .canvasFlip && single?.kind == .pixels ? single : nil
        if target != .permutation, target != .move,
           let reason = InkOperation.freeTransform.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            throw TransformRefusal(reason)
        }
        if selectionLayer != nil, doc.colorMode == .cmyk, hardSelection == false {
            throw TransformRefusal("Feathered selections cannot be transformed on native CMYK plates.")
        }
        if doc.selection != nil, selectionLayer?.locks.contains(.transparency) == true {
            throw TransformRefusal("Transparency is locked.")
        }

        // Without a pixel selection, Move leaves position-locked layers where they are and takes the rest.
        let leavesLockedBehind = target == .move && doc.selection == nil
        var members: [Member] = []
        func collect(_ layers: [Layer], insideSelection: Bool, visible: Bool) throws(TransformRefusal) {
            for layer in layers {
                let applies = insideSelection || selected.contains(layer.id)
                if leavesLockedBehind, applies, layer.locks.contains(.position) { continue }
                let shown = visible && layer.isVisible
                let member = Member(layer: layer, isShown: shown, canvas: doc.bounds)
                // Adjustments and solid fills cover the canvas. Only their masks have a place on it.
                let hasPlace = layer.kind != .adjustment && layer.kind != .solidColor
                    && (layer.kind != .gradientFill || target == .canvasFlip)
                    && (layer.kind != .patternFill || member.movesPattern)
                let hasOwnGeometry = !layer.isGroup || member.hasLinkedMask || member.movesPatternOverlay
                if applies && (hasPlace || member.hasLinkedMask) {
                    if !shown && !insideSelection { throw TransformRefusal("“\(layer.name)” is hidden.") }
                    if !leavesLockedBehind, layer.locks.contains(.pixels) { throw TransformRefusal("“\(layer.name)” is locked.") }
                    if layer.locks.contains(.position) { throw TransformRefusal("“\(layer.name)” is position-locked.") }
                    if target == .perspective, let refusal = member.projectiveRefusal { throw refusal }
                    if target == .warp, let refusal = member.warpRefusal { throw refusal }
                    if hasOwnGeometry { members.append(member) }
                }
                // Move takes a board as a unit, whatever it holds.
                if target == .move, applies, layer.artboard != nil { continue }
                if let children = layer.children {
                    let before = members.count
                    try collect(children, insideSelection: applies, visible: shown)
                    // A group's pivot follows its children without giving the group bounds of its own.
                    if applies, !hasOwnGeometry, layer.psdReferencePoint != nil, members.count > before {
                        members.append(member)
                    }
                }
            }
        }
        if let single {
            let visible = doc.parentID(of: single.id).map(doc.isEffectivelyVisible) ?? true
            try collect([single], insideSelection: false, visible: visible)
        } else {
            try collect(doc.layers, insideSelection: false, visible: true)
        }
        guard target == .move || members.contains(where: {
            $0.canHaveBounds || (target == .canvasFlip && $0.isShown && $0.layer.kind == .gradientFill)
        }) else {
            let reason: String
            switch single?.kind {
            case .group: reason = "The group has no content to transform."
            case .adjustment: reason = "Adjustment layers have no content to transform."
            case .gradientFill: reason = "Gradient fill layers have no pixels to transform. Rasterize the layer first."
            case .patternFill: reason = "Link the pattern to the layer or add a linked mask to transform it."
            case .solidColor: reason = "Solid color layers have no bounds to transform."
            default: reason = selected.isEmpty ? "Select a layer to transform." : "The selected layers have no content to transform."
            }
            throw TransformRefusal(reason)
        }
        self.members = members
        self.selected = selected
        self.selectionLayer = selectionLayer
    }

    /// Reads the members' masks, so it belongs to opening the grid and not to the menu.
    func warpRefusal(_ regions: [IntRect?], in box: IntRect) -> TransformRefusal? {
        zip(members, regions).lazy.compactMap { $0.warpRefusal(bounds: $1, in: box) }.first
    }

    static func selected(in doc: Document) -> Set<LayerID> {
        doc.selectedLayerIDs.isEmpty ? Set(doc.activeLayerID.map { [$0] } ?? []) : doc.selectedLayerIDs
    }

    /// The box around what the members paint, given each one's own region. With only masks to place, it is around those.
    func box(_ regions: [IntRect?]) -> IntRect? {
        let shown = zip(members, regions).filter { $0.0.isShown }
        let content = shown.reduce(nil as IntRect?) { $0.union($1.1) }
        return content ?? shown.reduce(nil as IntRect?) { box, member in
            box.union(member.0.linkedMask.map { $0.bounds.offset(by: $0.origin) })
                .union(member.0.linkedVectorMask?.bounds)
        }
    }
}

private extension LayerMask {
    /// Whether it differs from its default value anywhere outside `rect`.
    func hasContent(outside rect: CGRect) -> Bool {
        let area = bounds.offset(by: origin)
        guard !area.isEmpty, !rect.contains(area.cgRect) else { return false }
        func differs<Value: Equatable>(_ data: [Value], from value: Value) -> Bool {
            data.withUnsafeBufferPointer { data in
                (0..<area.height).contains { y in
                    let row = Double(area.y + y), isInside = row >= rect.minY && row + 1 <= rect.maxY
                    return (0..<area.width).contains { x in
                        let column = Double(area.x + x)
                        if isInside, column >= rect.minX, column + 1 <= rect.maxX { return false }
                        return data[y * area.width + x] != value
                    }
                }
            }
        }
        if let words = wordBuffer { return differs(words.data, from: UInt16(defaultValue) * 257) }
        return differs(buffer.data, from: defaultValue)
    }
}
