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
        if target != .permutation,
           let reason = InkOperation.freeTransform.reason(mode: doc.colorMode, depth: doc.bitDepth) {
            throw TransformRefusal(reason)
        }
        if selectionLayer != nil, doc.colorMode == .cmyk, hardSelection == false {
            throw TransformRefusal("Feathered selections cannot be transformed on native CMYK plates.")
        }
        if doc.selection != nil, selectionLayer?.locks.contains(.transparency) == true {
            throw TransformRefusal("Transparency is locked.")
        }

        var members: [Member] = []
        func collect(_ layers: [Layer], insideSelection: Bool, visible: Bool) throws(TransformRefusal) {
            for layer in layers {
                let applies = insideSelection || selected.contains(layer.id)
                let shown = visible && layer.isVisible
                let member = Member(layer: layer, isShown: shown, canvas: doc.bounds)
                // Adjustments and solid fills cover the canvas. Only their masks have a place on it.
                let hasPlace = layer.kind != .adjustment && layer.kind != .solidColor
                    && (layer.kind != .gradientFill || target == .canvasFlip)
                    && (layer.kind != .patternFill || member.movesPattern)
                if applies && (hasPlace || member.hasLinkedMask) {
                    if !shown && !insideSelection { throw TransformRefusal("“\(layer.name)” is hidden.") }
                    if layer.locks.contains(.pixels) { throw TransformRefusal("“\(layer.name)” is locked.") }
                    if layer.locks.contains(.position) { throw TransformRefusal("“\(layer.name)” is position-locked.") }
                    if target == .perspective, let refusal = member.projectiveRefusal { throw refusal }
                    if !layer.isGroup || member.hasLinkedMask || member.movesPatternOverlay { members.append(member) }
                }
                if let children = layer.children {
                    try collect(children, insideSelection: applies, visible: shown)
                }
            }
        }
        if let single {
            let visible = doc.parentID(of: single.id).map(doc.isEffectivelyVisible) ?? true
            try collect([single], insideSelection: false, visible: visible)
        } else {
            try collect(doc.layers, insideSelection: false, visible: true)
        }
        guard members.contains(where: {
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
