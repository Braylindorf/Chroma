// Why a command can't run right now. `nil` means it can. Menus disable the item; buttons show the reason as
// their help tag (Aurora: disabled controls say why).
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import Foundation

public extension EditorSession {
    /// Reads observed state only (safe inside SwiftUI bodies and command builders).
    ///
    /// A rule about a layer takes the layer (`mergeDown(for:)`), so the Layers panel's context menu, which acts on the
    /// row it opened on, the menu bar and the commands share it. The property of the same name answers for the active layer.
    struct Availability {
        let doc: Document
        let session: EditorSession
        let exact16Reason: String?

        init(doc: Document, session: EditorSession) {
            self.doc = doc
            self.session = session
            self.exact16Reason = doc.exact16BitEditingUnavailableReason
        }

        var activeLayer: Layer? { doc.activeLayer }

        public var needsLayer: String? { activeLayer == nil ? "Select a layer first." : nil }

        public var needsPixelLayer: String? { exactPixelEdit }

        var exactPixelEdit: String? {
            guard let l = activeLayer else { return "Select a layer first." }
            if l.kind != .pixels { return EditorSession.nonPixelLayerReason(l) }
            if l.locks.contains(.pixels) { return "“\(l.name)” is locked." }
            return nil
        }

        /// Filters and adjustments edit the active layer's pixels or, on any kind of layer, its selected mask.
        var filterTarget: String? { session.paintTarget == .mask ? fill : exactPixelEdit }

        var fill: String? {
            if session.paintTarget == .mask {
                return MaskPixelOps.unavailableReason(in: doc, layer: activeLayer, selection: doc.selection)
            }
            if let reason = exactPixelEdit { return reason }
            if let id = doc.activeLayerID, !doc.isEffectivelyVisible(id) { return "The layer is hidden." }
            return nil
        }

        var solidFill: String? { fill }

        var patternFill: String? {
            if session.paintTarget == .mask { return fill }
            return InkOperation.patternFill.reason(mode: doc.colorMode, depth: doc.bitDepth) ?? fill
        }

        var stroke: String? {
            if doc.selection == nil { return "Make a selection to stroke." }
            if session.paintTarget == .mask { return fill }
            return InkOperation.stroke.reason(mode: doc.colorMode, depth: doc.bitDepth) ?? exactPixelEdit
        }

        var preserveFillTransparency: String? {
            if session.paintTarget == .mask { return "Layer masks have no transparency to preserve." }
            return locksTransparency ? "The layer's transparency is locked." : nil
        }

        var locksTransparency: Bool {
            session.paintTarget == .pixels && activeLayer?.locks.contains(.transparency) == true
        }

        var clearPixels: String? {
            if session.paintTarget == .mask { return fill }
            if doc.colorMode == .cmyk {
                return inkClipboardBusy ?? doc.inkClipboardReason(removing: true, maskTarget: false)
            }
            return clearPixelRaster
        }

        var clearPixelRaster: String? {
            if let reason = exactPixelEdit { return reason }
            if let reason = EditorSession.coverageLockReason(activeLayer, fallback: "Transparency is locked.") { return reason }
            if doc.colorMode == .cmyk, let id = doc.activeLayerID, !doc.isEffectivelyVisible(id) {
                return "The layer is hidden."
            }
            return nil
        }

        var makeSelection: String? { ImageOps.newMaskReason(doc.size) }

        public var needsSelection: String? { doc.selection == nil ? "Make a selection first." : nil }

        public var needsSelectionAndPixels: String? { needsSelection ?? needsPixelLayer }

        var copyPixels: String? {
            if doc.colorMode == .cmyk {
                return inkClipboardBusy ?? doc.inkClipboardReason(removing: false, maskTarget: session.paintTarget == .mask)
            }
            if activeLayer?.raster?.surface.format == .rgba16u { return nil }
            return InkOperation.clipboard.reason(mode: doc.colorMode, depth: doc.bitDepth)
        }

        var copyMergedPixels: String? {
            let reason = EditorSession.reason(.copyMerged, exact16: exact16Reason, mode: doc.colorMode, depth: doc.bitDepth)
            return doc.colorMode == .cmyk ? inkClipboardBusy ?? reason : reason
        }

        private var inkClipboardBusy: String? { session.isConvertingMode ? "A conversion is running." : nil }

        var cutPixels: String? {
            if doc.colorMode == .cmyk {
                return inkClipboardBusy ?? doc.inkClipboardReason(removing: true, maskTarget: session.paintTarget == .mask)
            }
            if let reason = InkOperation.clipboard.reason(mode: doc.colorMode, depth: doc.bitDepth)
                ?? EditorSession.pixelCutReason(doc) { return reason }
            switch activeLayer?.raster?.surface.format {
            case .rgba16u, .rgba32f: return nil
            default: return needsSelection
            }
        }

        public var copy: String? {
            guard let l = activeLayer else { return "Select a layer first." }
            return l.raster == nil && l.inkRaster == nil ? "“\(l.name)” has no pixels to copy." : nil
        }

        /// Select Pixels, ⌘-click on a thumbnail and Select ▸ Load Selection from Layer.
        public var loadSelection: String? { loadSelection(for: doc.activeLayerID) }

        func loadSelection(for id: LayerID?) -> String? {
            guard let layer = layer(id) else { return "Select a layer first." }
            if let makeSelection { return makeSelection }
            return SelectionOps.hasCoverage(layer, canvas: doc.size) ? nil : "The layer has no pixels to select."
        }

        public var mergeDown: String? { mergeDown(for: doc.activeLayerID) }

        func mergeDown(for id: LayerID?) -> String? {
            guard let id, let sib = doc.siblings(of: id) else { return "Select a layer first." }
            guard sib.index > 0 else { return "There's no layer below to merge into." }
            let below = sib.layers[sib.index - 1]
            guard below.kind == .pixels else { return "The layer below isn't a pixel layer." }
            // A hidden layer isn't in the composite, so merging would throw its pixels away.
            guard doc.isEffectivelyVisible(id), doc.isEffectivelyVisible(below.id) else { return "Show both layers to merge them." }
            let plan = EditorSession.mergeDownPlan(in: sib.layers, index: sib.index)
            if plan.bakesRuns, !sib.layers[plan.range.lowerBound].isVisible {
                return "Show the clipping base to merge these layers."
            }
            let bases = basesToGroup(before: plan, of: id, onto: below)
            if let name = bases.first.flatMap({ doc.layer($0) })?.name {
                let others = bases.count == 1 ? "" : bases.count == 2 ? " and 1 other layer being merged" : " and \(bases.count - 1) other layers being merged"
                return "Merging could change the picture. To merge anyway, turn on Blend Clipped Layers as Group in Blending Options for “\(name)”\(others)."
            }
            if !plan.keepsBaseAppearance, let name = doc.layerLosingEffectBackdrop(in: sib.layers[plan.range], besides: id) {
                return "Effects on “\(name)” blend with layers below the merge. Use Merge Visible to keep their appearance."
            }
            return mergeCompositeReason
        }

        /// The fewest layers whose clipped layers have to blend as a group to allow the merge. A base that is merged with a layer
        /// clipped to it takes its other clipped layers along only while they blend on their own.
        private func basesToGroup(before plan: EditorSession.MergeDownPlan, of id: LayerID, onto below: Layer) -> [LayerID] {
            let bases = doc.basesLosingTheirBackdrop(ifMerging: plan.range, besides: id)
            guard bases.count > 1, below.separatesClippedLayers else { return bases }
            var grouped = doc
            grouped.updateLayer(below.id) { $0.blendsClippedLayersAsGroup = true }
            guard let siblings = grouped.siblings(of: id) else { return bases }
            let smaller = EditorSession.mergeDownPlan(in: siblings.layers, index: siblings.index)
            let others = grouped.basesLosingTheirBackdrop(ifMerging: smaller.range, besides: id)
            return others.count + 1 < bases.count ? [below.id] + others : bases
        }

        fileprivate var mergeCompositeReason: String? {
            EditorSession.reason(.merge, exact16: doc.exact16BitEditingUnavailableReason, mode: doc.colorMode, depth: doc.bitDepth)
        }

        public var mergeVisible: String? { mergeVisible(including: { _ in }) }

        func mergeVisible(including include: (LayerID) -> Void) -> String? {
            mergeCompositeReason ?? doc.layerCensus(merging: include).mergeVisibleReason
        }

        public var flatten: String? {
            if let reason = mergeCompositeReason { return reason }
            if isFlat { return "The image is already flat." }
            // The dense path holds both the composite and its white matte at once.
            guard doc.colorMode != .cmyk, doc.pixelFormat != .rgba32f, exact16Reason == nil else { return nil }
            return DocumentSizeLimit.reason(doc.size, bytesPerPixel: 2 * PixelBuffer.bytesPerPixel,
                                            memory: EditorSession.flattenMemory)
        }

        /// Position lock makes a Background, but its pixels can still let the white matte through.
        private var isFlat: Bool {
            guard doc.layers.count == 1, let layer = doc.layers.first, layer.isBackgroundLayer,
                  layer.isVisible, layer.mask == nil, layer.vectorMask?.affectsCoverage != true, layer.style == nil,
                  layer.opacity == 1, layer.fillOpacity == 1, layer.blendMode == .normal, layer.knockout == .none,
                  let key = FlattenRaster(layer.content, size: doc.size) else { return false }
            if let cached = session.flattenCoverage, cached.key == key { return cached.opaque }

            // Bound the cost of a cold menu query. Flatten itself records opaque output at every size.
            guard doc.size.area <= 4096 else { return false }
            func coversCanvas(_ opaque: (IntPoint) -> Bool) -> Bool {
                for y in 0..<doc.size.height {
                    for x in 0..<doc.size.width where !opaque(IntPoint(x: x, y: y)) { return false }
                }
                return true
            }
            let opaque: Bool
            switch layer.content {
            case .pixels(let raster): opaque = coversCanvas { raster.pixel(atDocument: $0).w == 1 }
            case .inks(let raster): opaque = coversCanvas { raster.sample(at: $0).alpha == raster.format.maximum }
            default: return false
            }
            session.flattenCoverage = (key, opaque)
            return opaque
        }

        public var rasterize: String? { rasterize(for: doc.activeLayerID) }

        /// A layer with pixels defines a pattern from them. Any other layer uses the composite.
        var definePattern: String? { needsLayer ?? (activeLayer?.raster == nil ? doc.exactCompositeReason : nil) }

        func rasterize(for id: LayerID?) -> String? {
            guard let l = layer(id) else { return "Select a layer first." }
            return EditorSession.rasterizeReason(l, in: doc)
        }

        /// Group Layers, which takes the whole layer selection.
        public var group: String? { group(EditorSession.layerIDsForDeletion(in: doc)) }

        func group(_ ids: Set<LayerID>) -> String? {
            guard ids.contains(where: { doc.layer($0) != nil }) else { return "Select a layer first." }
            return doc.layers.contains { ids.contains($0.id) && $0.artboard != nil } ? "Artboards must stay at the top level." : nil
        }

        public var ungroup: String? { ungroup(for: doc.activeLayerID) }

        /// Ungrouping removes the group and keeps its children, so an empty group goes the way of a deleted layer.
        func ungroup(for id: LayerID?) -> String? {
            guard let id, let siblings = doc.siblings(of: id) else { return "Select a group to ungroup." }
            let group = siblings.layers[siblings.index]
            guard let children = group.children else { return "Select a group to ungroup." }
            if group.vectorMask != nil, children.count != 1 || children.first?.vectorMask != nil {
                return "Keep the layers grouped to retain the group’s vector mask."
            }
            if group.mask != nil {
                // Two masks on the same layer are multiplied before downsampling, unlike
                // masks on separate layers. Even a child with only a vector mask needs its group.
                guard children.count == 1, let child = children.first, child.mask == nil, child.vectorMask == nil else {
                    return "The group’s mask needs a single layer with no mask of its own."
                }
                // A group mask clips the finished composite. A child mask can instead shape effects,
                // change a clipping stack or act before the child blends with its backdrop.
                guard group.isVisible, group.artboard == nil, group.opacity == 1, group.fillOpacity == 1,
                      group.blendMode == .passThrough || group.blendMode == .normal,
                      group.knockout == .none, group.style?.drawsEffects != true, !group.isClippingMask,
                      !Document.hasClippedLayers(above: siblings.index, in: siblings.layers),
                      !child.isGroup, child.kind != .adjustment, child.blendMode == .normal,
                      child.knockout == .none, child.style?.drawsEffects != true, !child.isClippingMask else {
                    return "Keep the layers grouped to preserve how the mask affects the image."
                }
                if child.isBackgroundLayer, doc.layers.first?.id == id, Layer.revealsBackground(doc.layers) {
                    return "Keep the group so a knockout won’t reveal the masked layer as the Background."
                }
                if case .gradientFill(let fill) = child.content, fill.bounds(in: doc.bounds, for: group) != doc.bounds {
                    return "Moving the group mask would change the gradient. Turn off “Align with layer” first."
                }
            }
            return children.isEmpty ? EditorSession.lastLayerDeletionReason(in: doc, removing: [id]) : nil
        }

        public var hasMask: String? { activeLayer?.mask == nil ? "The layer has no mask." : nil }

        var newEffectLayer: String? {
            EditorSession.reason(.adjustmentLayer, exact16: exact16Reason, mode: doc.colorMode, depth: doc.bitDepth)
                ?? ImageOps.newMaskReason(doc.size, word: exact16Reason != nil)
        }

        func newLayerMask(for layer: Layer) -> String? {
            ImageOps.newMaskReason(doc.size, word: doc.pixelFormat == .rgba16u || layer.raster?.surface.format == .rgba16u)
        }

        public var canAddMask: String? { canAddMask(for: doc.activeLayerID) }

        func canAddMask(for id: LayerID?) -> String? {
            guard let l = layer(id) else { return "Select a layer first." }
            return l.mask == nil ? newLayerMask(for: l) : "The layer already has a mask."
        }

        public var applyMask: String? { applyMask(for: doc.activeLayerID) }

        func applyMask(for id: LayerID?) -> String? {
            if let reason = InkOperation.maskApplication.reason(mode: doc.colorMode, depth: doc.bitDepth) { return reason }
            guard let l = layer(id) else { return "Select a layer first." }
            if l.mask == nil { return "The layer has no mask." }
            if doc.colorMode == .cmyk {
                guard l.inkRaster != nil else { return "Masks can be applied to pixel layers only." }
                return l.locks.preventsCoverageChange ? CMYKDocumentError.lockedMaskApplication.errorDescription : nil
            }
            if [.gradientFill, .patternFill].contains(l.kind) { return EditorSession.fillRasterizeReason(l, in: doc) }
            guard l.kind == .pixels else { return "Masks can be applied to pixel layers only." }
            return EditorSession.coverageLockReason(l, fallback: "Unlock pixels and transparency to apply the layer mask.")
        }

        func addVectorMask(for id: LayerID?) -> String? {
            guard let l = layer(id) else { return "Select a layer first." }
            return l.vectorMask == nil ? Document.vectorMaskLockReason(l.locks) : "The layer already has a vector mask."
        }

        func addVectorMaskFromPath(for id: LayerID?) -> String? {
            session.pathRows.summary.makeShape.pathReason ?? addVectorMask(for: id)
        }

        /// Deleting the layer's vector mask, turning it on or off and linking it.
        func editVectorMask(for id: LayerID?) -> String? {
            guard let l = layer(id) else { return "Select a layer first." }
            return l.vectorMask == nil ? "The layer has no vector mask." : Document.vectorMaskLockReason(l.locks)
        }

        /// The layer mask that replaces both holds what they show, so a mask that is off would be lost.
        func rasterizeVectorMask(for id: LayerID?) -> String? {
            if let reason = editVectorMask(for: id) { return reason }
            guard let l = layer(id), let mask = l.vectorMask else { return nil }
            if !mask.isEnabled { return "Enable the vector mask to rasterize it." }
            guard mask.affectsCoverage else { return nil }
            if l.mask?.isEnabled == false { return "Enable or delete the layer mask first. Rasterizing would replace it." }
            return LayerCoverage.canRasterize(LayerCoverage(l).vectorCrop) ? nil : VectorMaskError.rasterTooLarge.errorDescription
        }

        public var clippingMask: String? { clippingMask(for: doc.activeLayerID) }

        func clippingMask(for id: LayerID?) -> String? { EditorSession.clippingMaskUnavailableReason(in: doc, for: id) }

        public func arrange(up: Bool) -> String? { arrange(up: up, for: doc.activeLayerID) }

        func arrange(up: Bool, for id: LayerID?) -> String? {
            guard let id, let sib = doc.siblings(of: id) else { return "Select a layer first." }
            if up { return sib.index < sib.layers.count - 1 ? nil : "The layer is already at the top." }
            return sib.index > 0 ? nil : "The layer is already at the bottom."
        }

        /// The Layer Style dialog. Its Blending Options page also serves layers that take no effects (adjustments).
        public var layerStyleDialog: String? { InkOperation.layerEffects.reason(mode: doc.colorMode, depth: doc.bitDepth) }

        func copyStyle(from id: LayerID?) -> String? {
            guard let l = layer(id) else { return "Select a layer first." }
            return l.style == nil ? "“\(l.name)” has no layer style." : nil
        }

        func pasteStyle(to ids: Set<LayerID>) -> String? {
            if let reason = layerStyleDialog { return reason }
            if styleTargets(ids).isEmpty { return session.styleProblem(ids.lazy.compactMap { doc.layer($0) }.first) }
            return session.app.copiedLayerStyle == nil ? "Copy a layer style first." : nil
        }

        func clearStyle(from ids: Set<LayerID>) -> String? {
            guard styledLayers(ids).isEmpty else { return nil }
            return ids.count == 1 ? copyStyle(from: ids.first) : "The selected layers have no layer style."
        }

        /// The layers among `ids` that Paste Layer Style changes.
        func styleTargets(_ ids: Set<LayerID>) -> Set<LayerID> {
            ids.filter { id in doc.layer(id).map { session.styleProblem($0) == nil } ?? false }
        }

        /// The layers among `ids` that Clear Layer Style changes.
        func styledLayers(_ ids: Set<LayerID>) -> Set<LayerID> { ids.filter { doc.layer($0)?.style != nil } }

        /// Placing image files as layers: a drop on the canvas.
        public var placeImages: String? {
            if let reason = InkOperation.paste.reason(mode: doc.colorMode, depth: doc.bitDepth) { return reason }
            return session.isConvertingMode ? "Wait for the running conversion to finish." : nil
        }

        private func layer(_ id: LayerID?) -> Layer? { id.flatMap { doc.layer($0) } }

        public var deleteLayer: String? {
            deleteLayerReason(for: EditorSession.layerIDsForDeletion(in: doc))
        }

        func deleteLayerReason(for ids: Set<LayerID>) -> String? {
            guard ids.contains(where: { doc.layer($0) != nil }) else { return "Select a layer first." }
            return EditorSession.lastLayerDeletionReason(in: doc, removing: ids)
        }

        public var reselect: String? { session.lastSelection == nil ? "There's no earlier selection." : nil }
        public var lastFilter: String? { session.lastFilter == nil ? "No filter has been applied yet." : nil }
        public var clearGuides: String? { doc.guides.isEmpty ? "There are no guides." : nil }
    }

    /// Observes `menuFacts` rather than every structure change, so menus and help tags re-render only
    /// when one of these answers changes (selecting another pixel layer usually changes none of them).
    var availability: Availability { _ = menuFacts; return Availability(doc: document, session: self) }
}

extension EditorSession {
    @TaskLocal static var flattenMemory = ProcessInfo.processInfo.physicalMemory

    /// Revisions are unique across native ink and RGB rasters. Translation leaves a revision unchanged.
    struct FlattenRaster: Equatable {
        let revision: UInt64
        let offset: IntPoint
        let size: IntSize

        init?(_ content: LayerContent, size: IntSize) {
            switch content {
            case .pixels(let raster): (revision, offset) = (raster.surface.storageRevision, raster.offset)
            case .inks(let raster): (revision, offset) = (raster.revision, raster.offset)
            default: return nil
            }
            self.size = size
        }
    }

    var quickPNGReason: String? { menuFacts.quickPNGReason }

    var updateEffectsAndFillsReason: String? {
        inkReason(.layerEffects) ?? (menuFacts.style.hasEarlierDrawing ? nil : "No effects or fills need updating.")
    }

    /// Why File ▸ Print and Page Setup can't open, or nil.
    var printReason: String? {
        if isPrinting { return "Printing is already open for this document." }
        return isConvertingMode ? "Wait for the running conversion to finish." : nil
    }

    static func layerIDsForDeletion(in document: Document) -> Set<LayerID> {
        if !document.selectedLayerIDs.isEmpty { return document.selectedLayerIDs }
        if let id = document.activeLayerID { return [id] }
        return []
    }

    static func lastLayerDeletionReason(in document: Document, removing ids: Set<LayerID>) -> String? {
        document.lastLayerDeletionReason(removing: ids)
    }

    /// Why a non-pixel layer can't take pixel edits. Only kinds Rasterize accepts are told to rasterize.
    static func nonPixelLayerReason(_ layer: Layer) -> String {
        switch layer.kind {
        case .text, .shape, .solidColor, .gradientFill, .patternFill:
            "“\(layer.name)” isn't a pixel layer. Rasterize it first."
        default:
            "“\(layer.name)” isn't a pixel layer. Select a pixel layer."
        }
    }

    static func rasterizeReason(_ layer: Layer, in document: Document) -> String? {
        if let raster = layer.raster, raster.surface.format == .rgba16u, layer.style?.hasVisibleEffects == true {
            if let reason = document.exactCompositeReason ?? Compositor.exactStyleBakeReason(layer) { return reason }
            if !layer.transparencyShapesLayer { return nil }
            // Menu facts ask after every commit, so this stops at the first stored sample instead of measuring the plane.
            let hasSamples = raster.declaredExtent != nil || raster.surface.tiles.values.contains { tile in
                tile.uniformPixelBits.map { $0 != 0 } ?? tile.withUnsafeBytes { bytes in bytes.contains { $0 != 0 } }
            }
            return hasSamples ? nil : "“\(layer.name)” has no pixels to rasterize."
        }
        if Compositor.canBakePatternStyle(layer) { return Compositor.patternStyleBakeReason(layer, in: document) }
        switch layer.kind {
        case .text, .shape, .solidColor: return nil
        case .gradientFill, .patternFill: return fillRasterizeReason(layer, in: document)
        default: return "Only type, shape and fill layers can be rasterized."
        }
    }

    private static func fillRasterizeReason(_ layer: Layer, in document: Document) -> String? {
        let fill = layer.kind == .patternFill ? "pattern fill" : "gradient fill"
        if document.colorMode == .cmyk { return "The \(fill) is unavailable in native CMYK documents." }
        if layer.locks.contains(.pixels) || layer.locks.contains(.transparency) {
            return "Unlock pixels and transparency to rasterize the \(fill)."
        }
        return nil
    }

    static func coverageLockReason(_ layer: Layer?, fallback: String) -> String? {
        guard let layer, layer.locks.preventsCoverageChange else { return nil }
        return layer.raster?.surface.format == .rgba16u
            ? "Unlock pixels and transparency to change exact 16-bit coverage." : fallback
    }

    static func clippingMaskUnavailableReason(in document: Document, for id: LayerID?) -> String? {
        if let reason = InkOperation.clipping.reason(mode: document.colorMode, depth: document.bitDepth) { return reason }
        guard let id, let siblings = document.siblings(of: id) else { return "Select a layer first." }
        // Releasing is always possible, including a flag left on a layer that moved to the bottom of its stack.
        if siblings.layers[siblings.index].isClippingMask { return nil }
        guard siblings.index > 0 else { return "There's no layer below to clip to." }
        let below = siblings.layers[..<siblings.index]
        let base = below.last { !$0.isClippingMask } ?? below.first
        return base?.kind == .adjustment ? "Clip the adjustment below to a layer with content first." : nil
    }
}

/// Everything the menu bar shows that depends on the document: every `Availability` answer plus the few
/// titles that name state. `EditorSession` recomputes it after each structural change and writes it only
/// when it differs; menu bodies read it instead of the document, so most edits don't rebuild the menu bar.
public struct MenuFacts: Equatable, Sendable {
    var reasons: [String?] = []
    /// Layer ▸ Layer Mask ▸ Disable/Enable.
    public var maskEnabled: Bool?
    var vectorMask = VectorMaskFacts()
    /// Layer ▸ Create/Release Clipping Mask.
    public var isClippingMask = false
    var clippingMaskReason: String?
    var mergeVisibleReason: String?
    var artboardExportReason: String?
    /// Type ▸ Convert to Paragraph/Point Text (nil: no text layer).
    public var paragraphText: Bool?
    public var convertTextReason: String?
    /// Type ▸ Create Work Path and Type ▸ Convert to Shape.
    var typeWorkPathReason: String?
    var typeShapeReason: String?
    /// Layer ▸ Layer Style and the Copy/Paste/Clear Layer Style items.
    public var style = StyleFacts()
    /// Image ▸ Mode.
    public var pixelFormat: PixelFormat = .rgba8
    var activeRasterFormat: PixelFormat?
    var maskEditReason: String?
    public var colorMode: ColorMode = .rgb
    public var bitDepth: BitDepth = .eight
    public var pixelAspectRatio: PixelAspectRatio = .square
    var exact16Reason: String?
    var quickPNGReason: String?
    var layerAlignment: LayerAlignment.Availability?
    var layerTransform: String?
    var perspectiveTransform: String?
    var warpTransform: String?
    var layerTurn: String?
    var layerFlip: String?
    var transformAgain: String?

    /// The active layer's vector mask, for Layer ▸ Vector Mask, Make ▸ Mask and the Paths panel.
    struct VectorMaskFacts: Equatable, Sendable {
        var isEnabled = true
        var isLinked = true
        var addReason: String?
        var addFromPathReason: String?
        var editReason: String?
        var rasterizeReason: String?
    }

    /// What the layer-style menu items show for the active layer and the layer selection.
    public struct StyleFacts: Equatable, Sendable {
        public var hasActiveLayer = false
        /// Why effects can't be added to the active layer (nil: they can).
        public var problem: String? = "Select a layer first."
        public var activeHasStyle = false
        var activeHasPatternOverlay = false
        public var selectionHasStyle = false
        public var hasStyledLayers = false
        public var allEffectsHidden = false
        var hasEarlierDrawing = false
    }

    @MainActor init() {}

    @MainActor init(_ session: EditorSession) {
        let a = EditorSession.Availability(doc: session.document, session: session)
        clippingMaskReason = a.clippingMask
        let census = session.document.layerCensus()
        mergeVisibleReason = a.mergeCompositeReason ?? census.mergeVisibleReason
        reasons = [a.needsLayer, a.needsPixelLayer, a.needsSelection, a.copy, a.mergeDown, a.flatten,
                   a.rasterize, a.ungroup, a.hasMask, a.canAddMask, a.applyMask, a.arrange(up: true),
                   a.arrange(up: false), a.deleteLayer, a.clearGuides, a.exactPixelEdit, a.fill, a.copyPixels, a.cutPixels, a.clearPixels,
                   a.patternFill, a.stroke, a.preserveFillTransparency, a.loadSelection, a.group, a.definePattern,
                   a.makeSelection, a.newEffectLayer]
        let active = session.document.activeLayer
        activeRasterFormat = active?.raster?.surface.format
        if session.paintTarget == .mask { maskEditReason = a.fill }
        maskEnabled = active?.mask?.isEnabled
        let id = active?.id
        vectorMask = VectorMaskFacts(isEnabled: active?.vectorMask?.isEnabled ?? true, isLinked: active?.vectorMask?.isLinked ?? true,
                                     addReason: a.addVectorMask(for: id), addFromPathReason: a.addVectorMaskFromPath(for: id),
                                     editReason: a.editVectorMask(for: id), rasterizeReason: a.rasterizeVectorMask(for: id))
        isClippingMask = active?.isClippingMask ?? false
        paragraphText = session.convertibleTextLayer?.isParagraph
        convertTextReason = session.convertTextUnavailableReason
        typeWorkPathReason = session.typeConversionReason(.workPath)
        typeShapeReason = session.typeConversionReason(.shape)
        let doc = session.document
        let hardSelection = session.hardInkTransformSelection()
        layerTransform = SelectionTools.layerTransformReason(in: doc)
        perspectiveTransform = SelectionTools.layerTransformReason(in: doc, mode: .perspective)
        warpTransform = SelectionTools.layerTransformReason(in: doc, mode: .warp)
        layerTurn = SelectionTools.repeatTransformReason(.turn(.half), in: doc,
                                                         hardSelection: hardSelection)
        layerFlip = SelectionTools.flipLayerReason(in: doc)
        if let repeatOperation = session.lastLayerTransform {
            transformAgain = SelectionTools.repeatTransformReason(repeatOperation, in: doc,
                                                                   hardSelection: hardSelection)
        } else {
            transformAgain = "Apply a transform first."
        }
        layerAlignment = LayerAlignment.Availability(in: doc)
        artboardExportReason = ArtboardExport.unavailableReason(in: doc)
        pixelFormat = doc.pixelFormat
        colorMode = doc.colorMode
        bitDepth = doc.bitDepth
        exact16Reason = a.exact16Reason
        quickPNGReason = ExportFormat.png.unavailableReason(in: doc.colorMode)
        pixelAspectRatio = doc.pixelAspectRatio
        style = StyleFacts(hasActiveLayer: active != nil, problem: session.styleProblem(active), activeHasStyle: active?.style != nil,
                           activeHasPatternOverlay: active?.style?.patternOverlay != nil, selectionHasStyle: doc.selectionHasStyle, hasStyledLayers: census.styled > 0,
                           allEffectsHidden: census.styled > 0 && census.enabled == 0, hasEarlierDrawing: census.earlier)
    }
}
