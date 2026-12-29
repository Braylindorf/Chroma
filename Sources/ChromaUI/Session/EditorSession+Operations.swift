// Document operations used by menus, panels and dialogs.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import Foundation

public enum MaskInit: Sendable { case revealAll, hideAll, revealSelection, hideSelection, revealSelectionOrAll }

public extension EditorSession {
    // MARK: Layer selection

    func selectLayer(_ id: LayerID, extend: Bool = false) {
        changeLayerFocus { [layerRows] d in
            if extend {
                if d.selectedLayerIDs.contains(id), d.selectedLayerIDs.count > 1 {
                    d.selectedLayerIDs.remove(id)
                    if d.activeLayerID == id {
                        // Prefer the closest selected row, breaking ties toward the top of the panel.
                        let rows = layerRows.rows
                        let index = rows.firstIndex { $0.id == id } ?? 0
                        let selected = d.selectedLayerIDs
                        let nearest = rows.indices.lazy.filter { selected.contains(rows[$0].id) }
                            .min { abs($0 - index) < abs($1 - index) }
                        // A collapsed group can hide every remaining selection.
                        d.activeLayerID = nearest.map { rows[$0].id }
                            ?? d.layerTree.first { selected.contains($0.layer.id) }?.layer.id
                    }
                } else {
                    d.selectedLayerIDs.insert(id); d.activeLayerID = id
                }
            } else {
                d.setActiveLayer(id)
            }
        }
    }

    // MARK: Create

    func addLayer(_ layer: Layer, name: String) {
        addLayer(layer, name: name, generatedName: nil)
    }

    private func addLayer(_ layer: Layer, name: String, generatedName: String?, clipToBelow: Bool = false) {
        if document.colorMode == .cmyk {
            var candidate = document
            candidate.layers = [layer]
            do { try candidate.validateInkStack() } catch { showMessage(error.localizedDescription); return }
        }
        perform(name) { d in
            var layer = layer
            if let generatedName { layer.name = d.nextLayerName(prefix: generatedName) }
            Self.insertNewLayer(layer, into: &d)
            if clipToBelow, Self.clippingMaskUnavailableReason(in: d, for: layer.id) == nil {
                d.updateLayer(layer.id) { $0.isClippingMask = true }
            }
        }
    }

    nonisolated internal static func insertNewLayer(_ layer: Layer, into document: inout Document) {
        let anchor = document.activeLayerID
        if layer.artboard != nil {
            document.layers.append(layer)
        } else if let active = anchor, document.layer(active)?.isGroup == true,
                  document.layer(active)?.children?.isEmpty == true {
            document.insert(layer, intoGroup: active)
        } else {
            document.insertNewContent(layer, above: anchor)
        }
        document.setActiveLayer(layer.id)
    }

    func newLayer() {
        if let format = document.inkFormat {
            addLayer(Layer(name: "Layer", content: .inks(CMYKRaster(format: format))), name: "New Layer", generatedName: "Layer")
            return
        }
        addLayer(.pixels(document.nextLayerName(), format: document.pixelFormat), name: "New Layer")
    }

    func newGroup() {
        addLayer(.group("Group"), name: "New Group", generatedName: "Group")
    }

    /// Adds an adjustment, optionally starting a clipping mask in the same history step.
    func addAdjustmentLayer(_ adjustment: Adjustment, clipToBelow: Bool = false) {
        guard canCreateEffectLayer() else { return }
        var l = Layer(name: adjustment.kind.displayName + " 1", content: .adjustment(adjustment))
        l.mask = newEffectLayerMask()
        addLayer(l, name: "New \(adjustment.kind.displayName) Layer", generatedName: adjustment.kind.displayName, clipToBelow: clipToBelow)
    }

    func addSolidColorLayer(_ color: RGBA) {
        guard canCreateEffectLayer() else { return }
        var l = Layer(name: "Color Fill 1", content: .solidColor(document.constrainColor(color)))
        l.mask = newEffectLayerMask()
        recordingPaint(.color(document.constrainColor(color))) { addLayer(l, name: "New Fill Layer", generatedName: "Color Fill") }
    }

    /// Adds the Gradient tool's gradient as a live fill, running up the canvas.
    func addGradientFillLayer() {
        guard canCreateEffectLayer() else { return }
        let gradient = GradientPresetStore.currentToolGradient(for: app).mappingColors(document.constrainInterfaceColor)
        var l = Layer(name: "Gradient Fill 1", content: .gradientFill(GradientFill(gradient: gradient)))
        l.mask = newEffectLayerMask()
        addLayer(l, name: "New Fill Layer", generatedName: "Gradient Fill")
    }

    /// Adds the pattern last chosen for the Pattern Stamp or Fill as a live fill, from the corner of the canvas.
    func addPatternFillLayer() {
        guard canCreateEffectLayer() else { return }
        let pattern = patternStore.selectedPattern
        if let reason = Self.fillLayerReason(pattern) { showMessage(reason); return }
        guard let pattern else { return }
        let fill = document.constrainPatternFill(PatternFill(pattern: pattern))
        guard fill.isValid else { showMessage(Self.unusableFillPattern(pattern)); return }
        var l = Layer(name: "Pattern Fill 1", content: .patternFill(fill))
        l.mask = newEffectLayerMask()
        addLayer(l, name: "New Fill Layer", generatedName: "Pattern Fill")
    }

    private func canCreateEffectLayer() -> Bool {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = availability.newEffectLayer { showMessage(reason); return false }
        return true
    }

    private func newEffectLayerMask() -> LayerMask {
        guard document.exact16BitEditingUnavailableReason != nil else { return LayerMask(size: document.size) }
        var mask = LayerMask(size: .zero)
        mask.setWordBuffer(GrayMask16(size: document.size, value: .max))
        return mask
    }

    func duplicateActiveLayer() {
        guard let id = document.activeLayerID else { return }
        duplicateLayer(id)
    }

    func duplicateLayer(_ id: LayerID) {
        endPendingToolEdits()
        guard let l = document.layer(id) else { return }
        var copy = Self.reidentified(l)
        copy.name = l.name + " copy"
        if document.exact16BitEditingUnavailableReason == nil { copy.convertRasters(to: document.pixelFormat) }
        perform("Duplicate Layer") { d in
            d.insert(copy, above: l.id)
            d.setActiveLayer(copy.id)
        }
    }

    /// Fresh ids for a layer subtree (duplicates must not share ids).
    nonisolated static func reidentified(_ l: Layer) -> Layer {
        var c = l
        c.id = LayerID()
        c.withChildren { kids in kids = kids.map { reidentified($0) } }
        return c
    }

    // MARK: Delete / reorder

    @discardableResult
    func deleteSelectedLayers() -> Bool {
        deleteLayers(Self.layerIDsForDeletion(in: document), selecting: nil)
    }

    func deleteLayers(_ ids: Set<LayerID>) {
        deleteLayers(ids, selecting: nil)
    }

    /// Context-menu deletion focuses its target after pending edits on that target have been discarded.
    @discardableResult
    internal func deleteLayers(_ requested: Set<LayerID>, selecting target: LayerID?) -> Bool {
        let source = isPreviewing ? committedDocument : document
        let ids = requested.filter { source.layer($0) != nil }
        guard !ids.isEmpty else { return false }
        if let reason = Self.lastLayerDeletionReason(in: source, removing: ids) {
            showMessage(reason)
            return false
        }
        // A pending transform or move of a layer being deleted is dropped, not applied first.
        endPendingToolEdits(removing: ids)
        endPreviewIfNeeded()
        // Settling an inline text edit can remove an empty text layer.
        guard ids.contains(where: { document.layer($0) != nil }) else { return false }
        if let reason = Self.lastLayerDeletionReason(in: document, removing: ids) {
            showMessage(reason)
            return false
        }
        if let target, document.layer(target) != nil { selectLayer(target) }
        perform(ids.count > 1 ? "Delete Layers" : "Delete Layer") { d in
            let lowest = ids.compactMap { d.indexPath(of: $0) }.min { $0.lexicographicallyPrecedes($1) }
            let next = lowest.flatMap { d.layer(at: $0)?.id }.flatMap { d.neighbor(of: $0, removing: ids) }
            for id in ids { d.removeLayer(id) }
            guard d.activeLayerID == nil else { return }
            d.setActiveLayer(next ?? d.layers.last?.id)
        }
        return true
    }

    func moveLayer(_ id: LayerID, by delta: Int) {
        endPendingToolEdits()
        if let reason = availability.arrange(up: delta > 0, for: id) { showMessage(reason); return }
        perform(delta > 0 ? "Bring Forward" : "Send Backward") { d in d.moveLayer(id, by: delta) }
    }

    /// Moves a layer to `index` (bottom-to-top) inside `parent` (nil = root). Used by drag-reorder.
    func moveLayer(_ id: LayerID, toParent parent: LayerID?, index: Int) {
        guard id != parent else { return }
        if let p = parent, isDescendant(p, of: id) { return }
        if parent != nil, document.layer(id)?.artboard != nil {
            showMessage("Artboards must stay at the top level.")
            return
        }
        perform("Move Layer") { d in
            guard let l = d.removeLayer(id) else { return }
            if let p = parent {
                d.updateLayer(p) { g in g.withChildren { $0.insert(l, at: clamp(index, 0, $0.count)) } }
            } else {
                d.layers.insert(l, at: clamp(index, 0, d.layers.count))
            }
            d.setActiveLayer(id)
        }
    }

    func isDescendant(_ candidate: LayerID, of ancestor: LayerID) -> Bool {
        var cur = document.parentID(of: candidate)
        while let c = cur { if c == ancestor { return true }; cur = document.parentID(of: c) }
        return false
    }

    // MARK: Properties

    func setVisibility(_ id: LayerID, _ visible: Bool) {
        perform(visible ? "Show Layer" : "Hide Layer") { d in d.updateLayer(id) { $0.isVisible = visible } }
    }

    /// Live property change. Pass `commit: false` while a slider drags and `true` on release.
    func setOpacity(_ id: LayerID, _ value: Float, commit: Bool) {
        endPendingToolEdits()
        document.updateLayer(id) { $0.opacity = clamp(value, 0, 1) }
        onInvalidate?(nil)
        if commit { self.commit("Opacity") }
    }

    func setFillOpacity(_ id: LayerID, _ value: Float, commit: Bool) {
        endPendingToolEdits()
        document.updateLayer(id) { $0.fillOpacity = clamp(value, 0, 1) }
        onInvalidate?(nil)
        if commit { self.commit("Fill Opacity") }
    }

    func setBlendMode(_ id: LayerID, _ mode: BlendMode) {
        if document.colorMode == .cmyk, mode != .normal, !(mode == .passThrough && document.layer(id)?.isGroup == true) {
            showMessage("CMYK layers support Normal blending. Groups also support Pass Through.")
            return
        }
        perform("Blending Change") { d in d.updateLayer(id) { $0.blendMode = mode } }
    }

    func renameLayer(_ id: LayerID, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        perform("Rename Layer") { d in d.updateLayer(id) { $0.name = n } }
    }

    func setLocks(_ id: LayerID, _ locks: LayerLocks) {
        perform(locks.isEmpty ? "Unlock Layer" : "Lock Layer") { d in d.updateLayer(id) { $0.locks = locks } }
    }

    func toggleClippingMask(_ id: LayerID) {
        if let reason = Self.clippingMaskUnavailableReason(in: document, for: id) {
            showMessage(reason)
            return
        }
        perform("Clipping Mask") { d in d.updateLayer(id) { $0.isClippingMask.toggle() } }
    }

    func setGroupExpanded(_ id: LayerID, _ expanded: Bool) {
        setGroupDisclosure(id, expanded: expanded)
    }

    /// Live adjustment-layer edit (Properties panel). `commit: true` records history.
    func updateAdjustment(_ id: LayerID, _ adjustment: Adjustment, commit: Bool) {
        if let reason = document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        endPendingToolEdits()
        document.updateLayer(id) { $0.content = .adjustment(adjustment) }
        onInvalidate?(nil)
        if commit { self.commit("Modify \(adjustment.kind.displayName) Layer") }
    }

    func updateSolidColor(_ id: LayerID, _ color: RGBA, commit: Bool) {
        if let reason = document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        endPendingToolEdits()
        let content = LayerContent.solidColor(document.constrainColor(color))
        document.updateLayer(id) { $0.content = content }
        onInvalidate?(nil)
        guard commit else { return }
        if case .solidColor(let before)? = committedDocument.layer(id)?.content, case .solidColor(let after) = content, before == after { return }
        self.commit("Modify Fill Layer")
    }

    /// Live Gradient Fill edit. The compositor draws the fill, so a step of a drag writes only its settings.
    func updateGradientFill(_ id: LayerID, _ fill: GradientFill, commit: Bool) {
        if let reason = document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        guard allows(.adjustmentLayer) else { return }
        endPendingToolEdits()
        let fill = fill.mappingColors(document.constrainColor)
        guard fill.isValid, document.layer(id)?.kind == .gradientFill else { return }
        document.updateLayer(id) { $0.content = .gradientFill(fill) }
        onInvalidate?(nil)
        guard commit else { return }
        if case .gradientFill(fill)? = committedDocument.layer(id)?.content { return }
        self.commit("Modify Fill Layer")
    }

    /// Live Pattern Fill edit. A step of a drag writes only the placement: pixels are converted only when
    /// another pattern is chosen.
    func updatePatternFill(_ id: LayerID, _ fill: PatternFill, commit: Bool) {
        if let reason = document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        guard allows(.adjustmentLayer) else { return }
        endPendingToolEdits()
        guard case .patternFill(let shown)? = document.layer(id)?.content else { return }
        let fill = fill.storage == shown.storage ? PatternFill(storage: shown.storage, placement: fill.placement)
            : document.constrainPatternFill(fill)
        guard fill.isValid else { return }
        document.updateLayer(id) { $0.content = .patternFill(fill) }
        redrawPattern(id, live: commit ? nil : fill, overlay: false)
        guard commit else { return }
        if case .patternFill(fill)? = committedDocument.layer(id)?.content { return }
        self.commit("Modify Fill Layer")
    }

    /// Text/shape edits: re-renders the layer's raster cache.
    func updateText(_ id: LayerID, _ text: TextContent, commit name: String?) {
        if let reason = toolUnavailableReason(.text) ?? document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        if case .text(let old, _)? = committedDocument.layer(id)?.content, text.boxSize != old.boxSize,
           let reason = document.layer(id).flatMap(Self.shapeLockReason) { showMessage(reason); return }
        // The open editor follows its layer, so editing that layer's text keeps the edit going.
        endPendingToolEdits(sparing: id == textEditingLayerID ? .text : nil)
        let text = text.mappingColors(document.constrainColor)
        let baseline = committedDocument.layer(id)?.raster
        let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: vectorRasterFormat(id), retaining: baseline)
        document.updateLayer(id) { $0.content = .text(text, rendered: raster) }
        onInvalidate?(nil)
        if let name { commit(name) }
    }

    func updateShape(_ id: LayerID, _ shape: ShapeContent, commit name: String?) {
        if let reason = toolUnavailableReason(.rectangle) ?? document.layer(id).flatMap(Self.contentLockReason) { showMessage(reason); return }
        endPendingToolEdits()
        // Ending the Pen's drawing can remove a shape that has only its first anchor.
        guard document.layer(id) != nil else { return }
        var shape = shape
        shape.fill = shape.fill.map(document.constrainColor)
        shape.stroke = shape.stroke.map(document.constrainColor)
        let committed = committedDocument.layer(id)
        var changed = true
        if case .shape(let old, _)? = committed?.content {
            if !shape.isPlaced(like: old), let reason = committed.flatMap(Self.shapeLockReason) { showMessage(reason); return }
            changed = shape != old
        }
        let space = document.colorSpace, format = vectorRasterFormat(id)
        document.updateLayer(id) { $0.place(shape, from: committed, colorSpace: space, format: format) }
        onInvalidate?(nil)
        if let name, changed { commit(name) }
    }

    /// Why the settings of an adjustment, a fill, type or a shape can't change (nil: they can).
    static func contentLockReason(_ layer: Layer) -> String? {
        layer.contentLockReason
    }

    /// Finishes a transform or a drag still open on the canvas before a Properties edit of the layer starts.
    /// Returns the layer's content when that changed it.
    func settleBeforeEditing(_ id: LayerID) -> LayerContent? {
        let before = document.layer(id)
        endPendingToolEdits()
        guard let after = document.layer(id) else { return nil }
        return switch (before?.content, after.content) {
        case (.shape(let a, _)?, .shape(let b, _)): a == b ? nil : after.content
        case (.text(let a, _)?, .text(let b, _)): a == b ? nil : after.content
        default: nil
        }
    }

    /// Why a shape or a paragraph's box can't be moved or resized (nil: it can).
    static func shapeLockReason(_ layer: Layer) -> String? {
        layer.shapeLockReason
    }

    func vectorRasterFormat(_ id: LayerID) -> PixelFormat { document.vectorRasterFormat(id) }

    /// Converts a text/shape/fill layer to plain pixels.
    func rasterizeLayer(_ id: LayerID) {
        endPendingToolEdits()
        guard let l = document.layer(id) else { return }
        if let reason = Self.rasterizeReason(l, in: document) { showMessage(reason); return }
        let exactStyle = l.raster?.surface.format == .rgba16u && l.style?.hasVisibleEffects == true
        if exactStyle || Compositor.canBakePatternStyle(l) {
            do {
                let raster = try exactStyle ? compositor.bakingExactStyle(for: l, in: document)
                    : compositor.bakingPatternStyle(for: l, in: document)
                let hasClips = document.siblings(of: id).map { Document.hasClippedLayers(above: $0.index, in: $0.layers) } ?? false
                performImmediately("Rasterize Layer Style") { d in
                    d.updateLayer(id) { layer in
                        layer.content = .pixels(raster)
                        layer.style = nil
                        layer.mask = nil
                        layer.vectorMask = nil
                        layer.effectShapeMask = nil
                        layer.opacity = 1
                        layer.fillOpacity = 1
                        layer.knockout = .none
                        layer.blendsInteriorEffectsAsGroup = false
                    }
                }
                if document.activeLayerID == id { paintTarget = .pixels }
                // The pixels blend as a whole, and the effects blended with the layer on its backdrop.
                if l.drawsEffectsOnComposite(hasClips: hasClips) { showMessage("The layer may look different with its effects merged into its pixels.") }
            } catch { showMessage(error.localizedDescription) }
            return
        }
        perform("Rasterize Layer") { d in
            let size = d.size
            let format = d.pixelFormat
            d.updateLayer(id) { layer in
                switch l.content {
                case .text(_, var raster), .shape(_, var raster):
                    if raster.surface.format != .rgba16u, format != .rgba16u {
                        raster.surface = raster.surface.converted(to: format)
                    }
                    layer.content = .pixels(raster)
                case .gradientFill(let fill):
                    layer.content = .pixels(fill.raster(in: IntRect(size: size), for: l, format: format))
                    if format == .rgba16u { layer.mask?.promoteTo16Bit() }
                case .patternFill(let fill):
                    layer.content = .pixels(fill.raster(in: IntRect(size: size), format: format))
                    if format == .rgba16u { layer.mask?.promoteTo16Bit() }
                case .solidColor(let color) where format == .rgba16u || format == .rgba32f:
                    var raster = RasterContent(format: format)
                    raster.surface.fill(premultiplied: color.premultiplied, in: IntRect(size: size))
                    layer.content = .pixels(raster)
                case .solidColor(let color):
                    layer.content = .pixels(RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: color),
                                                          format: format))
                default: break
                }
            }
        }
    }

    // MARK: Layer styles

    /// Layer ▸ Update Effects and Fills. The colors already belong to the document's color mode.
    func updateEffectsAndFills() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard allows(.layerEffects), menuFacts.style.hasEarlierDrawing else { return }
        var updated = document
        guard updated.updateEffectsAndFills() else { return }
        performImmediately("Update Effects and Fills", constrainingEdits: false) { $0 = updated }
        showMessage("Effects and fills updated.")
    }

    /// Live style edit (Layer Style dialog). `commit` records one history step.
    func setLayerStyle(_ id: LayerID, _ style: LayerStyle?, commit name: String?) {
        guard allows(.layerEffects), style?.patternOverlay?.isValid != false else { return }
        endPendingToolEdits()
        let overlay = style?.patternOverlay
        let live = name == nil && overlay?.isEnabled == true && overlay != document.layer(id)?.style?.patternOverlay
        document.updateLayer(id) { $0.style = (style?.isEmpty ?? true) ? nil : style }
        redrawPattern(id, live: live ? overlay?.fill : nil, overlay: true)
        if let name { self.commit(name) }
    }

    func setGlobalLight(_ light: GlobalLight, commit name: String?) {
        endPendingToolEdits()
        document.globalLight = light
        onInvalidate?(nil)
        if let name { self.commit(name) }
    }

    /// Layer ▸ Layer Style ▸ Copy / Paste / Clear. The menu bar copies from the active layer and pastes to the selected
    /// ones; the Layers panel's context menu names its layers.
    func copyLayerStyle(from id: LayerID? = nil) {
        let id = id ?? document.activeLayerID
        if let reason = availability.copyStyle(from: id) { showMessage(reason); return }
        app.copiedLayerStyle = id.flatMap { document.layer($0) }?.style
        app.copiedLayerStyleGrayProfile = document.usesGrayProfile ? document.colorProfile : nil
    }
    func pasteLayerStyle(to layers: Set<LayerID>? = nil) {
        endPendingToolEdits()
        let layers = layers ?? Self.layerIDsForDeletion(in: document)
        if let reason = availability.pasteStyle(to: layers) { showMessage(reason); return }
        guard var style = app.copiedLayerStyle else { return }
        if document.usesGrayProfile, app.copiedLayerStyleGrayProfile?.digest != document.colorProfile.digest {
            let source = app.copiedLayerStyleGrayProfile?.graySpace
            style = style.mappingColors { color in
                let srgb = source.map { $0.previewInChrome($0.constrain(color)) } ?? color
                return document.grayCodeFromInterface(srgb)
            }
        }
        let ids = availability.styleTargets(layers)
        var changedDrawing = false
        perform("Paste Layer Style") { d in
            for id in ids {
                d.updateLayer(id) { layer in
                    let replacement = style.matchingDrawing(of: layer.style)
                    if replacement.usesCoverageDrawing != style.usesCoverageDrawing { changedDrawing = true }
                    layer.style = replacement
                }
            }
        }
        if changedDrawing { explainEffectDrawingChange(in: style, on: Set(ids)) }
    }
    func clearLayerStyle(from layers: Set<LayerID>? = nil) {
        endPendingToolEdits()
        let layers = layers ?? Self.layerIDsForDeletion(in: document)
        if let reason = availability.clearStyle(from: layers) { showMessage(reason); return }
        let ids = availability.styledLayers(layers)
        perform("Clear Layer Style") { d in for id in ids { d.updateLayer(id) { $0.style = nil } } }
    }

    // MARK: Masks

    func addMask(_ id: LayerID, _ kind: MaskInit) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        let needsSelection = kind == .revealSelection || kind == .hideSelection
        if let reason = availability.canAddMask(for: id) ?? (needsSelection ? availability.needsSelection : nil) {
            showMessage(reason)
            return
        }
        let size = document.size
        let sel = document.selection
        perform("Add Layer Mask") { d in
            let exact = d.pixelFormat == .rgba16u
            d.updateLayer(id) { l in
                switch kind {
                case .revealAll: l.mask = LayerMask(size: size, fill: 255)
                case .hideAll: l.mask = LayerMask(size: size, fill: 0)
                case .revealSelection, .revealSelectionOrAll:
                    // Add Layer Mask reveals everything only when the finished selection is empty.
                    if let sel {
                        var mask = LayerMask(size: .zero, fill: 0)
                        mask.buffer = sel.mask
                        l.mask = mask
                    } else {
                        l.mask = LayerMask(size: size, fill: 255)
                    }
                case .hideSelection:
                    var m = LayerMask(size: size, fill: 255)
                    if let s = sel { m.buffer = s.mask.inverted() }
                    l.mask = m
                }
                if exact || l.raster?.surface.format == .rgba16u { l.mask?.promoteTo16Bit() }
            }
        }
    }

    func deleteMask(_ id: LayerID) { perform("Delete Layer Mask") { d in d.updateLayer(id) { $0.mask = nil } } }

    func setMaskEnabled(_ id: LayerID, _ enabled: Bool) {
        perform(enabled ? "Enable Layer Mask" : "Disable Layer Mask") { d in d.updateLayer(id) { $0.mask?.isEnabled = enabled; $0.mask?.touch() } }
    }

    /// Bakes the mask into the layer's alpha.
    func applyMask(_ id: LayerID) {
        guard document.colorMode != .cmyk || allows(.maskApplication) else { return }
        endPendingToolEdits()
        guard let l = document.layer(id), let m = l.mask else { return }
        if let reason = availability.applyMask(for: id) { showMessage(reason); return }
        if document.colorMode == .cmyk {
            do {
                try perform("Apply Layer Mask") { try $0.applyInkLayerMask(id) }
            } catch {
                showMessage(error.localizedDescription)
            }
            return
        }
        perform("Apply Layer Mask") { d in
            let word = d.bitDepth != .eight
            if [.gradientFill, .patternFill].contains(l.kind) {
                var pixelMaskOnly = l
                pixelMaskOnly.vectorMask = nil
                let coverage = LayerCoverage(pixelMaskOnly)
                let raster: RasterContent
                switch l.content {
                case .gradientFill(let fill):
                    raster = fill.raster(in: d.bounds, for: l, format: d.pixelFormat, applying: coverage)
                case .patternFill(let fill):
                    raster = fill.raster(in: d.bounds, format: d.pixelFormat, applying: coverage)
                default: return
                }
                d.updateLayer(id) {
                    $0.content = .pixels(raster)
                    $0.mask = nil
                }
                return
            }
            d.updateLayer(id) { layer in
                layer.withPixels { PixelOps.applyMask(m, to: &$0, word: word) }
                layer.mask = nil
                layer.effectShapeMask = nil
            }
        }
    }

    // MARK: Merge / group

    func mergeDown() {
        guard let id = document.activeLayerID else { return }
        mergeDown(id)
    }

    struct MergeDownPlan {
        let range: ClosedRange<Int>
        let keepsClippingMask: Bool
        let keepsBaseAppearance: Bool
        let bakesRuns: Bool
    }

    static func mergeDownPlan(in siblings: [Layer], index: Int) -> MergeDownPlan {
        let below = index - 1
        let upperRun = Layer.clippingRun(in: siblings, containing: index)
        let lowerRun = Layer.clippingRun(in: siblings, containing: below)
        let pair = below...index
        let clipsShareBase = below > upperRun.lowerBound
        let keepsClippingMask = clipsShareBase && siblings[pair].allSatisfy {
            $0.blendMode == .normal && $0.kind != .adjustment && $0.style?.hasVisibleEffects != true
        }
        // Backdrop-dependent clips must be baked with their base and the rest of the run. So must clips that show without the
        // base's own content, because the merged pixels would clip them to less than the base covers.
        let bakesRuns = upperRun != lowerRun || (clipsShareBase && !keepsClippingMask)
            || (!clipsShareBase && siblings[below].separatesClippedLayers)
        let range = bakesRuns ? lowerRun.lowerBound...(upperRun.upperBound - 1) : pair
        // Grouped clips alter only the base's colors. Its mode and effects can still need the layers below.
        let base = siblings[range.lowerBound]
        let keepsBaseAppearance = upperRun == lowerRun && !keepsClippingMask && !base.separatesClippedLayers
            && base.kind == .pixels && base.raster != nil && (base.blendMode != .normal || base.style?.drawsEffects == true)
        return MergeDownPlan(range: range, keepsClippingMask: keepsClippingMask,
                             keepsBaseAppearance: keepsBaseAppearance, bakesRuns: bakesRuns)
    }

    func mergeDown(_ id: LayerID) {
        guard allows(.merge) else { return }
        endPendingToolEdits()
        if let reason = availability.mergeDown(for: id) { showMessage(reason); return }
        guard let sib = document.siblings(of: id), sib.index > 0 else { return }
        let plan = Self.mergeDownPlan(in: sib.layers, index: sib.index)
        let layers = sib.layers[plan.range].filter(\.isVisible)
        guard let target = layers.first?.id else { return }
        mergeLayers(Set(layers.map(\.id)), into: target, name: "Merge Down",
                    keepsClippingMask: plan.keepsClippingMask, keepsBaseAppearance: plan.keepsBaseAppearance)
    }

    func mergeVisible() {
        guard allows(.merge) else { return }
        endPendingToolEdits()
        var ids = Set<LayerID>(), target: LayerID?
        let reason = availability.mergeVisible { id in
            if target == nil { target = id }
            ids.insert(id)
        }
        if let reason { showMessage(reason); return }
        guard let target else { return }
        mergeLayers(ids, into: target, name: "Merge Visible")
    }

    func flattenImage() {
        guard allows(.merge) else { return }
        endPendingToolEdits()
        if let reason = availability.flatten { showMessage(reason); return }
        let content: LayerContent
        do {
            if document.colorMode == .cmyk {
                content = .inks(try document.rasterizingInks(paperMatte: true))
            } else if document.pixelFormat != .rgba32f, document.exact16BitEditingUnavailableReason != nil {
                content = .pixels(try compositor.rasterizingExact16(document, whiteMatte: true))
            } else if document.pixelFormat == .rgba32f {
                content = .pixels(try compositor.rasterizingFloat32(document, whiteMatte: true))
            } else {
                let flat = try compositor.readComposite(document, region: document.bounds, only: nil)
                var bg = PixelBuffer(width: flat.width, height: flat.height, fill: .white)
                bg.composite(flat, at: .zero)
                content = .pixels(document.makeRaster(bg))
            }
        } catch {
            showMessage((error as? RenderError)?.description ?? error.localizedDescription)
            return
        }
        perform("Flatten Image") { d in
            self.flattenCoverage = FlattenRaster(content, size: d.size).map { ($0, true) }
            var l = Layer(name: "Background", content: content)
            l.locks = [.position]
            d.layers = [l]
            d.setActiveLayer(l.id)
        }
    }

    /// Composites `ids` and replaces `target` with the result; other merged layers are removed.
    func mergeLayers(_ ids: Set<LayerID>, into target: LayerID, name: String,
                     keepsClippingMask: Bool = false, keepsBaseAppearance: Bool = false) {
        guard allows(.merge) else { return }
        endPendingToolEdits()
        var source = document
        if keepsBaseAppearance {
            // Bake only the clipped colors, with the base's original alpha. The live layer
            // applies its effects, masks, Fill and blend mode once, on the real backdrop.
            source.updateLayer(target) {
                $0.style = nil
                $0.opacity = 1
                $0.fillOpacity = 1
                $0.blendMode = .normal
                $0.knockout = .none
                $0.mask = nil
                $0.vectorMask = nil
            }
        } else if keepsClippingMask {
            // Combine the clips over transparency. The merged layer applies the live base coverage once.
            for id in ids { source.updateLayer(id) { $0.isClippingMask = false } }
        }
        // The base can cast a shadow or glow into the canvas from off its edge, including after Trim.
        // Keep its native samples there. Clipped layers can change only the colors of its existing pixels.
        let previous = source.layer(target)?.raster
        let retain = keepsBaseAppearance && previous?.contentBounds().map { !source.bounds.contains($0) } == true
        let content: LayerContent
        do {
            if source.colorMode == .cmyk {
                content = .inks(try source.rasterizingInks(only: ids))
            } else if source.pixelFormat != .rgba32f, source.exact16BitEditingUnavailableReason != nil {
                let baseline = previous?.surface.format == .rgba16u ? (retain ? previous : previous?.clippingExact16(to: source.bounds)) : nil
                content = .pixels(try compositor.rasterizingExact16(source, only: ids, retaining: baseline))
            } else if source.pixelFormat == .rgba32f {
                let merged = try compositor.rasterizingFloat32(source, only: ids)
                if retain, var base = previous, base.surface.format == .rgba32f {
                    for coord in base.surface.tiles.keys {
                        let rect = TiledSurface.tileRect(coord).offset(by: base.offset).intersection(source.bounds)
                        if !rect.isEmpty { base.writeFloatPixels(merged.readFloatPixels(in: rect), in: rect, selection: nil) }
                    }
                    content = .pixels(base)
                } else { content = .pixels(merged) }
            } else {
                let flat = try compositor.readComposite(source, region: source.bounds, only: ids)
                if retain, var base = previous {
                    base.write(flat, atDocument: .zero)
                    content = .pixels(base)
                } else { content = .pixels(source.makeRaster(flat)) }
            }
        } catch {
            showMessage((error as? RenderError)?.description ?? error.localizedDescription)
            return
        }
        perform(name) { d in
            for id in ids where id != target { d.removeLayer(id) }
            d.updateLayer(target) { l in
                l.content = content
                if keepsBaseAppearance { return }
                // Reset baked properties before the result is composited again.
                l.opacity = 1; l.fillOpacity = 1; l.blendMode = .normal; l.knockout = .none; l.mask = nil; l.vectorMask = nil; l.effectShapeMask = nil
                l.transparencyShapesLayer = true
                l.blendsClippedLayersAsGroup = true; l.blendsInteriorEffectsAsGroup = false
                l.isClippingMask = keepsClippingMask
                l.style = nil
            }
            d.setActiveLayer(target)
        }
    }

    func groupSelectedLayers() {
        groupLayers(Self.layerIDsForDeletion(in: document))
    }

    func groupLayers(_ ids: Set<LayerID>) {
        endPendingToolEdits()
        if let reason = availability.group(ids) { showMessage(reason); return }
        // A selected child goes along inside its selected group.
        let ids = ids.filter { id in !ids.contains { isDescendant(id, of: $0) } }
        guard let anchor = ids.compactMap({ document.indexPath(of: $0) }).max(by: { $0.lexicographicallyPrecedes($1) }),
              let anchorID = document.layer(at: anchor)?.id else { return }
        perform("Group Layers") { d in
            // Keep panel order: collect bottom-to-top.
            let ordered = d.allLayers.filter { ids.contains($0.id) }
            var group = Layer.group(d.nextLayerName(prefix: "Group"))
            let placeholder = Layer.pixels("_", format: d.pixelFormat)
            d.insert(placeholder, above: anchorID)
            var kids: [Layer] = []
            for l in ordered { if let r = d.removeLayer(l.id) { kids.append(r) } }
            group.withChildren { $0 = kids }
            d.insert(group, above: placeholder.id)
            d.removeLayer(placeholder.id)
            d.setActiveLayer(group.id)
        }
    }

    func ungroup(_ id: LayerID) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = availability.ungroup(for: id) { showMessage(reason); return }
        guard let g = document.layer(id), var kids = g.children else { return }
        if kids.count == 1 {
            if let mask = g.mask {
                kids[0].mask = mask
                kids[0].layerMaskHidesEffects = g.layerMaskHidesEffects
            }
            if let vectorMask = g.vectorMask {
                kids[0].vectorMask = vectorMask
                kids[0].vectorMaskHidesEffects = g.vectorMaskHidesEffects
            }
        }
        perform("Ungroup Layers") { d in
            let next = kids.last?.id ?? d.neighbor(of: id, removing: [id])
            var anchor = id
            for k in kids { d.insert(k, above: anchor); anchor = k.id }
            d.removeLayer(id)
            d.setActiveLayer(next)
        }
    }

    // MARK: Selection

    func selectAll() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard allowsNewSelection() else { return }
        perform("Select All") { d in d.selection = .all(d.size) }
    }
    func deselect() {
        endPendingToolEdits()
        guard document.selection != nil else { return }
        perform("Deselect") { d in d.selection = nil }
    }
    func invertSelection() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard allowsNewSelection() else { return }
        perform("Inverse") { d in d.selection = d.selection?.inverted() ?? .all(d.size) }
    }
    func setSelection(_ s: Selection?, name: String) {
        perform(name) { d in d.selection = (s?.isEmpty ?? true) ? nil : s }
    }
    /// Select Pixels, and ⌘-click on a layer thumbnail.
    func selectLayerPixels(_ id: LayerID) {
        endPendingToolEdits()
        if let reason = availability.loadSelection(for: id) { showMessage(reason); return }
        guard let layer = document.layer(id), let selection = SelectionOps.fromAlpha(of: layer, canvas: document.size) else { return }
        setSelection(selection, name: "Load Selection")
    }

    // MARK: Pixel edits on the active layer

    /// Runs `body` on the active pixel layer's raster, or explains why it can't.
    func editActivePixels(_ name: String, allowsExact16: Bool = false,
                          _ body: (inout RasterContent, Document) throws -> Void) rethrows {
        guard allowsExact16 || allowsExact16BitEditing() else { return }
        guard document.colorMode != .cmyk else { showMessage("\(name) requires native CMYK pixel support."); return }
        endPendingToolEdits()
        guard let id = document.activeLayerID, let l = document.layer(id) else { showMessage("Select a layer first."); return }
        guard l.kind == .pixels else { showMessage(Self.nonPixelLayerReason(l)); return }
        guard !l.locks.contains(.pixels) else { showMessage("“\(l.name)” is locked."); return }
        let snapshot = document
        try performImmediately(name) { d in try d.updateLayer(id) { layer in try layer.withPixels { try body(&$0, snapshot) } } }
    }

    func editActiveMask(_ name: String, _ edit: (inout LayerMask, Document) throws -> Bool) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        let snapshot = document
        let layer = snapshot.activeLayer
        if let reason = MaskPixelOps.unavailableReason(in: snapshot, layer: layer, selection: snapshot.selection) {
            showMessage(reason)
            return
        }
        guard let layer, var mask = layer.mask else { return }
        do {
            guard try edit(&mask, snapshot) else { return }
            performImmediately(name) { $0.updateLayer(layer.id) { $0.mask = mask } }
        } catch { showMessage(String(describing: error)) }
    }

    func fillSelection(with color: RGBA, opacity: Float = 1, blendMode: BlendMode = .normal, preserveTransparency: Bool = false) {
        endPendingToolEdits()
        if let reason = availability.solidFill { showMessage(reason); return }
        guard opacity > 0 else { return }
        if paintTarget == .mask {
            recordingPaint(.color(document.constrainColor(color))) {
                editActiveMask("Fill") { mask, d in
                    try MaskPixelOps.fill(&mask, canvas: d.size, selection: d.selection, color: d.constrainColor(color),
                                          opacity: opacity, blendMode: blendMode)
                }
            }
            return
        }
        recordingPaint(.color(document.constrainColor(color))) {
            editActivePixels("Fill", allowsExact16: true) { r, d in
                PixelOps.fill(&r, canvas: d.size, selection: d.selection, color: d.constrainColor(color), opacity: opacity,
                              blendMode: blendMode,
                              preserveTransparency: preserveTransparency || d.activeLayer?.locks.contains(.transparency) == true)
            }
        }
    }

    func clearSelectedPixels() {
        endPendingToolEdits()
        if paintTarget == .mask {
            clearSelectedMask()
            return
        }
        if let reason = availability.clearPixels { showMessage(reason); return }
        if document.colorMode == .cmyk { clearInks(); return }
        clearActivePixelRaster()
    }

    private func clearSelectedMask() {
        editActiveMask("Clear") { mask, d in
            try MaskPixelOps.clear(&mask, canvas: d.size, selection: d.selection)
        }
    }

    private func clearActivePixelRaster(action: String = "Clear") {
        editActivePixels(action, allowsExact16: true) { r, d in
            PixelOps.clear(&r, canvas: d.size, selection: d.selection)
        }
    }

    func strokeSelection(width: Int, color: RGBA, location: StrokeLocation) {
        strokeSelection(width: width, color: color, location: location, blendMode: .normal, opacity: 1)
    }

    func applyFilter(_ filter: Filter) {
        if let reason = filterReason(filter.kind) { showMessage(reason); return }
        let engine = filterEngine
        if paintTarget == .mask {
            var applied = false
            editActiveMask(filter.kind.displayName) { mask, d in
                let changed = try engine.apply(filter, to: &mask, canvas: d.size, selection: d.selection)
                applied = true
                return changed
            }
            if applied { recordLastFilter(filter) }
            return
        }
        recordLastFilter(filter)
        do {
            try editActivePixels(filter.kind.displayName, allowsExact16: true) { r, d in
                try engine.applyDocumentFilter(filter, to: &r, canvas: d.size, selection: d.selection,
                                               mode: d.colorMode, pixelFormat: d.pixelFormat)
                if d.exact16BitEditingUnavailableReason == nil, d.pixelFormat != .rgba32f {
                    r.surface = r.surface.converted(to: d.pixelFormat)
                }
            }
        } catch { showMessage("\(error)") }
    }

    func applyAdjustment(_ adjustment: Adjustment) {
        if paintTarget == .mask {
            if let reason = adjustmentReason(adjustment.kind) { showMessage(reason); return }
            let engine = filterEngine
            editActiveMask(adjustment.kind.displayName) { mask, d in
                try engine.applyAdjustment(adjustment, to: &mask, canvas: d.size, selection: d.selection)
            }
            return
        }
        if document.colorMode == .cmyk { applyInkAdjustment(adjustment); return }
        if let reason = adjustmentReason(adjustment.kind) { showMessage(reason); return }
        let engine = filterEngine
        do {
            try editActivePixels(adjustment.kind.displayName, allowsExact16: true) { r, d in
                try engine.applyDocumentAdjustment(adjustment.resolved(for: d.colorProfile), to: &r, canvas: d.size,
                                                   selection: d.selection, mode: d.colorMode, pixelFormat: d.pixelFormat)
                if d.exact16BitEditingUnavailableReason == nil, d.pixelFormat != .rgba32f {
                    r.surface = r.surface.converted(to: d.pixelFormat)
                }
            }
        } catch { showMessage("\(error)") }
    }

    /// Image-menu operations that return a new document (ImageOps).
    func transformDocument(_ name: String, exactPermutation: Bool = false, operation: InkOperation = .transform,
                           _ op: (Document) -> Document) {
        guard (exactPermutation && document.colorMode != .cmyk) || allows(operation) else { return }
        performImmediately(name) { d in d = op(d) }
    }

    /// Turns or mirrors the whole document, or says why it can't. Returns whether it did.
    func mapCanvas(_ name: String, exactPermutation: Bool = false, operation: InkOperation = .transform,
                   _ op: (Document) throws -> Document?) -> Bool {
        guard (exactPermutation && document.colorMode != .cmyk) || allows(operation) else { return false }
        endPreviewIfNeeded()
        endPendingToolEdits()
        do {
            guard let mapped = try op(document) else {
                showMessage("\(name) exceeds the supported raster or mask dimensions.")
                return false
            }
            performImmediately(name) { $0 = mapped }
            return true
        } catch {
            showMessage(error.localizedDescription)
            return false
        }
    }

    func resizeImage(to size: IntSize, interpolation: Interpolation, resolution: Double) {
        guard allows(.imageSize) else { return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard size != document.size || resolution != document.resolution else { return }
        if let reason = DocumentSizeLimit.reason(size, in: document) { showMessage(reason); return }
        let resized = ImageOps.resizeImage(document, to: size, interpolation: interpolation, resolution: resolution)
        guard resized.size == size else {
            showMessage("Image Size exceeds the supported raster or mask dimensions.")
            return
        }
        performImmediately("Image Size") { $0 = resized }
    }

    /// Sets the document's channel depth as one undoable image operation.
    func convertMode(to format: PixelFormat) {
        convertMode(to: document.colorMode, depth: format.bitDepth)
    }

    // MARK: Clipboard

    func copy(merged: Bool = false) { copy(merged: merged, to: .general) }

    func copy(merged: Bool = false, to pasteboard: NSPasteboard) {
        endPendingToolEdits()
        if document.colorMode == .cmyk { copyInks(merged: merged, cut: false, to: pasteboard); return }
        if !merged, document.activeLayer?.raster?.surface.format == .rgba16u {
            copyExact16(cut: false, to: pasteboard)
            return
        }
        guard allows(merged ? .copyMerged : .clipboard) else { return }
        if merged, document.pixelFormat != .rgba32f, document.exact16BitEditingUnavailableReason != nil {
            copyExact16Merged(to: pasteboard)
            return
        }
        _ = copyRaster(merged: merged, to: pasteboard)
    }

    /// Exact integer and native ink copies have their own paths. Cut needs to know the clipboard accepted the image.
    private func copyRaster(merged: Bool, to pasteboard: NSPasteboard) -> Bool {
        if document.pixelFormat == .rgba32f || (!merged && document.activeLayer?.raster?.surface.format == .rgba32f) {
            return copyFloat32(merged: merged, to: pasteboard)
        }
        let d = document
        let source: RasterContent?
        if merged { source = d.makeRaster(compositeImage()) } else { source = d.activeLayer?.raster }
        guard let r = source, let (buf, _) = PixelOps.copy(r, canvas: d.size, selection: d.selection),
              let png = DocumentIO.encodePNG(buf, workingProfile: d.colorProfile) else {
            showMessage("Couldn’t copy the image.")
            return false
        }
        pasteboard.clearContents()
        defer { if pasteboard.name == .general { app.imageClipboardRevision &+= 1 } }
        guard pasteboard.setData(png, forType: .png) else {
            showMessage("Couldn’t put the image on the clipboard.")
            return false
        }
        return true
    }

    func cut() { cut(to: .general) }

    func cut(to pasteboard: NSPasteboard) {
        endPendingToolEdits()
        if document.colorMode == .cmyk { copyInks(merged: false, cut: true, to: pasteboard); return }
        guard allows(.clipboard) else { return }
        if let reason = availability.cutPixels { showMessage(reason); return }
        if document.activeLayer?.raster?.surface.format == .rgba16u {
            copyExact16(cut: true, to: pasteboard)
            return
        }
        guard copyRaster(merged: false, to: pasteboard) else { return }
        clearActivePixelRaster(action: "Cut")
    }

    /// Layer via Copy (⌘J) / Layer via Cut (⇧⌘J).
    func layerVia(cut: Bool) {
        endPendingToolEdits()
        if document.colorMode == .cmyk { layerViaInks(cut: cut); return }
        guard allows(.clipboard) else { return }
        if cut, let reason = availability.cutPixels { showMessage(reason); return }
        guard let source = document.activeLayer, let raster = source.raster else { return }
        let exact = raster.surface.format == .rgba16u
        let size = document.size
        let selection = document.selection
        guard let selected = PixelOps.copyRaster(raster, canvas: size, selection: selection, format: document.pixelFormat) else {
            if !exact { duplicateActiveLayer() }
            return
        }
        let layer = Layer(name: document.nextLayerName(), content: .pixels(selected))
        performImmediately(cut ? "Layer Via Cut" : "Layer Via Copy") { d in
            if cut, source.kind == .pixels {
                d.updateLayer(source.id) { source in
                    source.withPixels { raster in
                        if exact { PixelOps.cutExact16(&raster, selection: selection) }
                        else { PixelOps.clear(&raster, canvas: size, selection: selection) }
                    }
                }
            }
            d.insert(layer, above: source.id)
            d.setActiveLayer(layer.id)
        }
    }
}
