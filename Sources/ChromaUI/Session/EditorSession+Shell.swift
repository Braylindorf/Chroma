// Session operations behind the menus and the canvas host: view control, guides, reselect, last filter,
// arrange, document duplication and command availability.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import Foundation

/// The canvas view that shows a session. Lets menu commands and panels (Navigator) animate the view.
@MainActor
public protocol CanvasHosting: AnyObject {
    /// Moves the view to `viewport`, animating unless `animated` is false or Reduce Motion is on.
    func setViewport(_ viewport: Viewport, animated: Bool)
    /// Current canvas size in points.
    var canvasSize: CGSize { get }
}

public extension EditorSession {
    // MARK: View

    /// Sets the viewport through the canvas (animated) or directly when no canvas is attached.
    func setViewport(_ v: Viewport, animated: Bool = true) {
        if let host = canvasHost { host.setViewport(v, animated: animated) } else { viewport = v }
    }

    private var canvasCenter: CGPoint {
        let s = canvasHost?.canvasSize ?? viewSize
        return CGPoint(x: s.width / 2, y: s.height / 2)
    }
    private var canvasSize: CGSize { canvasHost?.canvasSize ?? viewSize }

    /// Zooms in view points per document pixel, keeping the view-space anchor fixed.
    func setZoom(_ zoom: Double, anchor: CGPoint? = nil, animated: Bool = true) {
        var v = viewport
        v.zoom(to: zoom, anchor: anchor ?? canvasCenter, viewSize: canvasSize)
        setViewport(v, animated: animated)
    }
    /// Zooms in device pixels per document pixel (1 = 100%).
    func setDisplayZoom(_ zoom: Double, anchor: CGPoint? = nil, animated: Bool = true) {
        setZoom(zoom / canvasBackingScale, anchor: anchor, animated: animated)
    }

    func zoomIn() { stepZoom(up: true) }
    func zoomOut() { stepZoom(up: false) }
    func stepZoom(up: Bool, anchor: CGPoint? = nil, animated: Bool = true) {
        setZoom(viewport.nextZoomStep(up: up, backingScale: canvasBackingScale), anchor: anchor, animated: animated)
    }
    var canZoomIn: Bool { viewport.zoom < Viewport.maxZoom - 1e-6 }
    var canZoomOut: Bool { viewport.zoom > Viewport.minZoom + 1e-6 }

    /// View ▸ Fit on Screen (⌘0). Keeps the view rotation.
    func fitOnScreen(animated: Bool = true) {
        var v = Viewport.fit(document.size, in: canvasSize, allowUpscale: true,
                             pixelAspect: document.pixelAspectRatio.ratio)
        v.rotation = viewport.rotation
        setViewport(v, animated: animated)
    }
    /// View ▸ 100% (⌘1).
    func actualPixels() { setDisplayZoom(1) }
    /// Sets the clockwise view angle around the view's center, keeping zoom and pan.
    func setViewRotation(_ degrees: Double, animated: Bool = false) {
        guard degrees.isFinite else { return }
        pendingTool(for: .rotateView)?.commitPending(self)
        let angle = clamp(degrees, -180, 180) / 180 * .pi
        guard angle != viewport.normalizedRotation else { return }
        var v = viewport
        v.rotation = angle
        setViewport(v, animated: animated)
    }

    var resetViewRotationReason: String? { viewLimits.isRotated ? nil : "The view is already level." }

    /// View ▸ Reset View Rotation, keeping zoom and center.
    func resetViewRotation() {
        guard resetViewRotationReason == nil else { return }
        setViewRotation(0, animated: true)
    }

    // MARK: Guides

    var newGuideUnavailableReason: String? { guidesLocked ? "Guides are locked." : nil }

    func addGuide(_ orientation: Guide.Orientation, at position: Double) {
        if let reason = newGuideUnavailableReason { showMessage(reason); return }
        guard position.isFinite else { return }
        perform("New Guide") { d in d.guides.append(Guide(orientation: orientation, position: position)) }
        showGuides = true
    }
    /// Live guide drag: `commit: false` while dragging, `true` on release.
    func moveGuide(_ id: UUID, to position: Double, commit: Bool) {
        endPendingToolEdits()
        guard let i = document.guides.firstIndex(where: { $0.id == id }) else { return }
        document.guides[i].position = position
        onOverlayInvalidate?()
        if commit { self.commit("Move Guide") }
    }
    func removeGuide(_ id: UUID) {
        perform("Delete Guide") { d in d.guides.removeAll { $0.id == id } }
    }
    func clearGuides() {
        guard !snapshot.guides.isEmpty else { return }
        perform("Clear Guides") { d in d.guides.removeAll() }
    }

    // MARK: Selection extras

    /// Select ▸ Subject uses the visible composite and shares Object Selection's request lifetime.
    func selectSubject() {
        endPreviewIfNeeded()
        endPendingToolEdits()
        SelectionTools.selectSubject(in: self)
    }

    func foregroundAnalysisSource() -> ForegroundAnalysisSource? {
        { document, region, maxDimension in
            try Compositor().foregroundAnalysisImage(document, in: region, maxDimension: maxDimension)
        }
    }

    func reselect() {
        endPreviewIfNeeded()
        // A pending subtraction can supply the very selection being recalled.
        endPendingToolEdits()
        guard let selection = lastSelection, selection.size == document.size else { return }
        setSelection(selection, name: "Reselect")
    }

    /// Select ▸ Grow / Similar (uses the Magic Wand tolerance and the merged image).
    func growSelection(similar: Bool) {
        guard allows(.colorSelection) else { return }
        endPendingToolEdits()
        guard document.selection != nil else { showMessage("Make a selection first."); return }
        endPreviewIfNeeded()
        SelectionTools.matchSelection(similar: similar, in: self)
    }

    /// Reads the image Color Range works on, off the main actor.
    package func colorRangeSource() -> @Sendable () throws -> ColorRangeImage {
        let canvas = document.size
        if let reason = ImageOps.newMaskReason(canvas) { return { throw FilterError.notEditable(reason) } }
        if let source = exactCompositeSource() {
            let bounds = document.bounds
            return { ColorRangeImage(raster: try source(bounds), canvas: canvas) }
        }
        let source = paintCompositeSource()
        return {
            let image = source()
            guard image.size == canvas else { throw FilterError.gpu("the image couldn’t be drawn") }
            return ColorRangeImage(image)
        }
    }

    /// Select ▸ Color Range with one color of the interface.
    func selectColorRange(_ color: RGBA, fuzziness: Double) -> Bool {
        selectColorRange(ColorRangeSamples(document.grayCodeFromInterface(color)), fuzziness: fuzziness, inverted: false)
    }

    /// Select ▸ Color Range. The samples are the document's own codes.
    package func selectColorRange(_ samples: ColorRangeSamples, fuzziness: Double, inverted: Bool) -> Bool {
        guard allows(.colorSelection) else { return false }
        endPendingToolEdits()
        guard allowsNewSelection() else { return false }
        let image: ColorRangeImage
        do {
            // The source below reads the composite this keeps for the commands that follow.
            if exactCompositeSource() == nil { _ = compositeImage() }
            image = try colorRangeSource()()
        } catch { showMessage("Couldn’t sample the composite: \(error)"); return false }
        setSelection(image.selection(samples, fuzziness: fuzziness, inverted: inverted), name: "Color Range")
        return true
    }

    /// Select ▸ Load Selection: from the active layer's transparency.
    func loadSelectionFromActiveLayer() {
        guard let id = document.activeLayerID else { showMessage("Select a layer first."); return }
        selectLayerPixels(id)
    }

    /// The Delete key on the canvas clears a selection on the paint target or deletes the selected layers.
    func deleteSelectedPixelsIfPossible() -> Bool {
        // While a selection is being made or dragged, Delete is about pixels, even if none stay selected.
        let aimsAtPixels = SelectionTools.isWorkingOnSelection(in: self)
        // A released selection decides what Delete targets. With no selection, what Move holds goes
        // with its layer, and a refused delete leaves it alone.
        endPendingToolEdits(sparing: .move)
        guard aimsAtPixels || document.selection != nil else { return deleteSelectedLayers() }
        if document.selection != nil, let reason = reasonToKeepSelectedPixels {
            showMessage(reason)
            return true
        }

        endPendingToolEdits()
        guard document.selection != nil else {
            showMessage("No selection is left on the canvas, so nothing was deleted.")
            return true
        }
        clearSelectedPixels()
        return true
    }

    /// Why Delete can't clear the selected part of the paint target (nil: it can).
    private var reasonToKeepSelectedPixels: String? {
        if paintTarget == .pixels, document.activeLayer?.kind != .pixels { return availability.needsPixelLayer }
        return availability.clearPixels
    }

    // MARK: Filters

    /// Remembers `filter` for Filter ▸ Last Filter. Dialogs that apply through preview call this too.
    func recordLastFilter(_ filter: Filter) { lastFilter = filter }

    func applyLastFilter() {
        guard let f = lastFilter else { return }
        applyFilter(f)
    }

    func filterReason(_ kind: FilterKind?, observed: Bool = false) -> String? {
        if paintTarget == .mask { return kind?.maskUnavailableReason ?? maskEditReason(observed: observed) }
        return rasterOperationReason(.filter, supportsExact16: kind?.supportsExact16Raster == true, observed: observed)
    }

    /// Filter menu entry: opens the dialog, or applies directly when the filter has no settings.
    func runFilter(_ kind: FilterKind) {
        if let reason = filterReason(kind) { showMessage(reason); return }
        if kind.isParameterless {
            finishColorSamples()
            applyFilter(kind.defaultValue(foreground: foregroundColor, background: backgroundColor))
        } else {
            activeDialog = .filter(kind)
        }
    }

    /// Image ▸ Adjustments entry.
    func runAdjustment(_ kind: AdjustmentKind) {
        if let reason = adjustmentReason(kind) { showMessage(reason); return }
        if kind.isParameterless { applyAdjustment(kind.defaultValue) } else { activeDialog = .adjustment(kind) }
    }

    func adjustmentReason(_ kind: AdjustmentKind, observed: Bool = false) -> String? {
        if paintTarget == .mask { return kind.maskUnavailableReason ?? maskEditReason(observed: observed) }
        let operation = InkOperation.adjustment(kind)
        return rasterOperationReason(operation, supportsExact16: operation.supportsExact16Raster, observed: observed)
    }

    func maskEditReason(observed: Bool = false) -> String? {
        if observed { return menuFacts.maskEditReason }
        return MaskPixelOps.unavailableReason(in: document, layer: document.activeLayer, selection: document.selection)
    }

    private func rasterOperationReason(_ operation: InkOperation, supportsExact16: Bool, observed: Bool) -> String? {
        let raster = observed ? menuFacts.activeRasterFormat : document.activeLayer?.raster?.surface.format
        let mode = observed ? menuFacts.colorMode : document.colorMode
        let depth = observed ? menuFacts.bitDepth : document.bitDepth
        if raster == .rgba16u, !supportsExact16 { return PixelFormat.exact16BitEditingUnavailableReason }
        return operation.reason(mode: mode, depth: depth)
    }

    // MARK: Arrange

    enum ArrangeTarget { case front, forward, backward, back }

    func arrangeActiveLayer(_ target: ArrangeTarget) {
        guard let id = document.activeLayerID else { return }
        arrangeLayer(id, target)
    }

    private func arrangeLayer(_ id: LayerID, _ target: ArrangeTarget) {
        endPendingToolEdits()
        guard let sib = document.siblings(of: id) else { return }
        let parent = document.parentID(of: id)
        switch target {
        case .forward: moveLayer(id, by: 1)
        case .backward: moveLayer(id, by: -1)
        case .front:
            guard sib.index < sib.layers.count - 1 else { return }
            perform("Bring to Front") { d in
                guard let l = d.removeLayer(id) else { return }
                if let p = parent { d.updateLayer(p) { g in g.withChildren { $0.append(l) } } } else { d.layers.append(l) }
                d.setActiveLayer(id)
            }
        case .back:
            guard sib.index > 0 else { return }
            perform("Send to Back") { d in
                guard let l = d.removeLayer(id) else { return }
                if let p = parent { d.updateLayer(p) { g in g.withChildren { $0.insert(l, at: 0) } } } else { d.layers.insert(l, at: 0) }
                d.setActiveLayer(id)
            }
        }
    }

    // MARK: Image

    /// Free Transform and its submenu named for what they act on: layers, or the path under the active path tool.
    var transformTitles: (free: String, submenu: String) {
        guard let path = pathTransform else { return ("Free Transform", "Transform") }
        return path.movesPoints ? ("Free Transform Points", "Transform Points") : ("Free Transform Path", "Transform Path")
    }

    func layerTransformReason(_ mode: TransformMode? = nil) -> String? {
        if let path = pathTransform { return path.reason(for: mode) }
        if mode == .warp { return menuFacts.warpTransform }
        return mode?.usesProjectiveCorners == true ? menuFacts.perspectiveTransform : menuFacts.layerTransform
    }

    var transformAgainReason: String? {
        // `transformAgain` finishes this transform and repeats it, or says why it can't. A number still in its field can
        // be all that changes an open box, so only the command knows whether there is something to repeat.
        if isApplyingTransform || isFreeTransforming { return nil }
        guard let path = pathTransform, let operation = lastLayerTransform else { return menuFacts.transformAgain }
        return path.reason(for: operation)
    }
    var turnReason: String? { pathTransform.map(\.reason) ?? menuFacts.layerTurn }
    var flipReason: String? { pathTransform.map(\.reason) ?? menuFacts.layerFlip }

    /// The document's own answer to `pathTransform`, for running a command.
    private var currentPathTransform: PathTransformFacts? {
        PathTools.transformFacts(for: activeToolID, tool: activeTool, in: self)
    }

    /// Applies a command to the path in one step, after the box that is open and anything else unfinished.
    private func transformPath(_ path: PathTransformFacts, _ operation: TransformRepeat, named name: String) {
        if let reason = path.reason(for: operation) { showMessage(reason); return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        PathTools.applyTransform(operation, named: name, with: activeToolID, in: self)
    }

    func beginLayerTransform(_ mode: TransformMode? = nil) {
        finishReleasedPaint()
        if let path = currentPathTransform {
            if let reason = path.reason(for: mode) { showMessage(reason); return }
            endPreviewIfNeeded()
            if !isFreeTransforming { endPendingToolEdits() }
            PathTools.beginTransform(with: activeToolID, mode: mode, in: self)
            return
        }
        // Grow or Similar can be running with Move already active. Keep an open transform when changing modes.
        SelectionTools.finishMatches(in: self)
        if let reason = SelectionTools.layerTransformReason(in: document, mode: mode) {
            showMessage(reason)
            return
        }
        endPreviewIfNeeded()
        SelectionTools.beginFreeTransform(self, mode: mode)
    }

    func turnActiveLayer(_ turn: LayerTurn) {
        let operation = TransformRepeat.turn(turn)
        if let path = currentPathTransform {
            if !SelectionTools.turnOpenTransform(turn, in: self) { transformPath(path, operation, named: turn.title) }
            return
        }
        if let reason = SelectionTools.repeatTransformReason(operation, in: document,
                                                             hardSelection: hardInkTransformSelection()) {
            showMessage(reason)
            return
        }
        if SelectionTools.turnOpenTransform(turn, in: self) { return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        SelectionTools.applyLayerTransform(operation, named: turn.title, in: self)
    }

    private func transformAgainRefusal(_ operation: TransformRepeat) -> String? {
        if let path = currentPathTransform { return path.reason(for: operation) }
        return SelectionTools.repeatTransformReason(operation, in: document, hardSelection: hardInkTransformSelection())
    }

    func transformAgain() {
        // A transform that has been applied but not landed is the one to repeat. If it comes to nothing, so does this, and
        // what it said stays. It goes first and alone, so that a step another tool records isn't taken for its own.
        if SelectionTools.isApplyingTransform(in: self) {
            let step = history.current.id
            tool(for: .move).resolvePendingPaint(self, includeInProgress: false)
            if history.current.id == step { return }
        }
        // The same goes for the open box, unless the command or a number in a field is refused, which leaves the box open.
        // An untouched box has nothing to repeat, and ends below like any other pending edit.
        switch SelectionTools.openTransform(in: self) {
        case .nothing: break
        case .refused: return
        case .transform(let open, let movesSelection):
            if let reason = transformAgainRefusal(open) { showMessage(reason); return }
            endPreviewIfNeeded()
            let step = history.current.id
            SelectionTools.applyOpenTransform(in: self)
            if history.current.id == step { return }
            // Without a selection the repeat would take the whole layer, pixels that were never in the box included.
            if movesSelection, document.selection == nil {
                showMessage("The transform left nothing selected on the canvas, so it wasn't repeated.")
                return
            }
        }
        finishReleasedPaint()
        guard let operation = lastLayerTransform else { showMessage("Apply a transform first."); return }
        if let reason = transformAgainRefusal(operation) { showMessage(reason); return }
        if let path = currentPathTransform { transformPath(path, operation, named: "Transform Again"); return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        SelectionTools.applyLayerTransform(operation, named: "Transform Again", in: self)
    }

    func flipActiveLayer(horizontal: Bool) {
        if let path = currentPathTransform {
            transformPath(path, .flip(horizontal: horizontal), named: horizontal ? "Flip Horizontal" : "Flip Vertical")
            return
        }
        if let reason = SelectionTools.flipLayerReason(in: document) {
            showMessage(reason)
            return
        }
        endPreviewIfNeeded()
        endPendingToolEdits()
        SelectionTools.flipActiveLayer(in: self, horizontal: horizontal)
    }

    func cropToSelection() {
        guard allows(.crop) else { return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        guard let r = document.selection?.bounds else { showMessage("Make a selection first."); return }
        if let reason = ImageOps.cropSizeRefusal(r.size) { showMessage(reason); return }
        let delete = options.selection.deleteCroppedPixels
        transformDocument("Crop", exactPermutation: true, operation: .crop) { ImageOps.crop($0, to: r, deletePixels: delete) }
        fitOnScreen(animated: false)
    }

    func trimTransparent() {
        guard allows(.trim) else { return }
        endPreviewIfNeeded()
        endPendingToolEdits()
        let result: Document
        do {
            result = try ImageOps.trim(document, renderedBounds: compositor.trimBounds)
        } catch {
            showMessage((error as? RenderError)?.description ?? error.localizedDescription)
            return
        }
        guard result.size != document.size else { return }
        performImmediately("Trim") { $0 = result }
        fitOnScreen(animated: false)
    }

    func rotateCanvas(_ rotation: CanvasRotation) {
        let name: String = switch rotation {
        case .half: "Rotate 180°"
        case .clockwise90: "Rotate 90° Clockwise"
        case .counterClockwise90: "Rotate 90° Counter Clockwise"
        case .arbitrary: "Rotate Canvas"
        }
        let interp = options.selection.interpolation
        if mapCanvas(name, operation: .rotate, { try ImageOps.rotatingCanvas($0, rotation, interpolation: interp) }) {
            fitOnScreen(animated: false)
        }
    }

    func flipCanvas(horizontal: Bool) {
        _ = mapCanvas(horizontal ? "Flip Canvas Horizontal" : "Flip Canvas Vertical", exactPermutation: true) {
            ImageOps.flippingCanvas($0, horizontal: horizontal)
        }
    }

    /// Image ▸ Duplicate: opens a copy in a new window.
    func duplicateDocument() {
        endPendingToolEdits()
        var copy = committedDocument
        if copy.exact16BitEditingUnavailableReason == nil { copy.convertPixelFormat(to: copy.pixelFormat) }
        app.adopt(copy, name: displayName + " copy").markNeverSaved()
    }

    /// Places pixels already in the document’s working space.
    func placeImage(_ buffer: PixelBuffer, named name: String, centeredAt documentPoint: CGPoint) {
        if document.colorMode == .cmyk {
            let source = Document(size: buffer.size, workingProfile: document.colorProfile,
                                  layers: [Layer.pixels(name, buffer: buffer)])
            placeImage(source, named: name, centeredAt: documentPoint)
            return
        }
        let origin = IntPoint(x: Int(documentPoint.x) - buffer.width / 2, y: Int(documentPoint.y) - buffer.height / 2)
        let l = Layer.pixels(name, buffer: buffer, at: origin, format: document.pixelFormat)
        addLayer(document.constrainedLayer(l), name: "Place")
    }

    // MARK: Brush keys

    /// The brush settings the `[` / `]` keys adjust for `tool`, if any.
    static func brushKeyPath(for tool: ToolID) -> WritableKeyPath<ToolOptions, BrushSettings>? {
        switch tool {
        case .brush: \.paint.brush
        case .mixerBrush: \.paint.mixerBrush.brush
        case .pencil: \.paint.pencil
        case .eraser: \.paint.eraser
        case .cloneStamp: \.paint.cloneStamp
        case .spotHealing: \.paint.healing
        case .healingBrush: \.paint.healingBrush
        case .patternStamp: \.paint.patternStamp
        case .colorReplacement: \.paint.colorReplacement.brush
        case .backgroundEraser: \.paint.backgroundEraser.brush
        case .blur, .sharpen, .smudge: \.paint.retouch
        case .dodge, .burn, .sponge: \.paint.toning
        default: nil
        }
    }

    /// The hardness the options bar shows for `tool` and Shift-`[` / `]` change, if any. The Pencil and the Eraser's
    /// Pencil and Block modes always draw a hard edge.
    static func hardnessKeyPath(for tool: ToolID, options: ToolOptions) -> WritableKeyPath<ToolOptions, Double>? {
        switch tool {
        case .selectionBrush: \.selection.selectionBrushHardness
        case .pencil: nil
        case .eraser where options.paint.eraserMode != .brush: nil
        default: brushKeyPath(for: tool)?.appending(path: \.hardness)
        }
    }

    /// The strength the digit keys set for `tool`, with the name its options bar gives it. Nil when the bar shows none.
    private static func strengthControl(for tool: ToolID) -> (name: String, value: WritableKeyPath<ToolOptions, Double>)? {
        switch tool {
        case .brush, .pencil, .eraser, .cloneStamp, .healingBrush, .patternStamp:
            brushKeyPath(for: tool).map { ("Opacity", $0.appending(path: \.opacity)) }
        case .paintBucket: ("Opacity", \.paint.fillOpacity)
        case .magicEraser: ("Opacity", \.paint.magicEraserOpacity)
        case .gradient: ("Opacity", \.paint.gradientOpacity)
        case .spotHealing: ("Flow", \.paint.healing.flow)
        case .mixerBrush: ("Flow", \.paint.mixerBrush.brush.flow)
        case .sponge: ("Flow", \.paint.toningExposure)
        case .dodge, .burn: ("Exposure", \.paint.toningExposure)
        case .blur, .sharpen, .smudge: ("Strength", \.paint.retouchStrength)
        default: nil
        }
    }

    /// `[` / `]`: the brush size steps.
    func stepBrushSize(up: Bool) {
        let diameter: WritableKeyPath<ToolOptions, Double>? = switch activeToolID {
        case .quickSelection: \.selection.quickSelectionDiameter
        case .selectionBrush: \.selection.selectionBrushDiameter
        case .remove: \.contentAware.removeDiameter
        default: nil
        }
        if let key = diameter {
            let d = options[keyPath: key]
            let range = key == \.selection.quickSelectionDiameter ? SelectionOptions.quickSelectionDiameters : 1...5000
            options[keyPath: key] = clamp(Self.brushDiameter(d, steppedUp: up), range.lowerBound, range.upperBound)
        } else if let kp = Self.brushKeyPath(for: activeToolID) {
            let d = options[keyPath: kp].diameter
            options[keyPath: kp].diameter = clamp(Self.brushDiameter(d, steppedUp: up).rounded(), 1, 5000)
        } else { return }
        invalidateOverlay()
    }

    /// The next diameter the bracket keys go to: the steps grow with the brush.
    static func brushDiameter(_ d: Double, steppedUp up: Bool) -> Double {
        func step(_ d: Double) -> Double {
            switch d { case ..<10: 1; case ..<100: 10; case ..<200: 25; case ..<300: 50; case ..<1000: 100; default: 250 }
        }
        return up ? d + step(d) : d - step(max(d - 1, 1))
    }

    /// Shift-`[` / `]`: hardness in 25% steps.
    func stepBrushHardness(up: Bool) {
        guard let hardness = Self.hardnessKeyPath(for: activeToolID, options: options) else { return }
        options[keyPath: hardness] = clamp(((options[keyPath: hardness] * 4).rounded() + (up ? 1 : -1)) / 4, 0, 1)
    }

    /// The brush flow Shift-digits set for `tool`. Nil when the options bar doesn't show it.
    private static func flowControl(for tool: ToolID) -> (name: String, value: WritableKeyPath<ToolOptions, Double>)? {
        switch tool {
        case .colorReplacement, .backgroundEraser, .blur, .sharpen, .smudge, .dodge, .burn, .sponge: nil
        default: brushKeyPath(for: tool).map { ("Flow", $0.appending(path: \.flow)) }
        }
    }

    /// Digit keys: the strength the active tool's options bar shows. A brush without one ignores them, and other
    /// tools set the active layer's opacity. With Shift (`flow`) they set a brush's Flow if the bar shows it.
    func setQuickOpacity(_ value: Double, flow: Bool = false) {
        let v = clamp(value, 0, 1)
        let strength = (flow ? Self.flowControl(for: activeToolID) : nil) ?? Self.strengthControl(for: activeToolID)
        if let strength {
            options[keyPath: strength.value] = v
        } else if Self.brushKeyPath(for: activeToolID) != nil {
            return
        } else if let id = document.activeLayerID {
            setOpacity(id, Float(v), commit: true)
        }
        showMessage("\(strength?.name ?? "Opacity") \(Int((v * 100).rounded()))%")
    }

    // MARK: Saving

    /// Formats `File ▸ Save` writes in place. Others need Save As.
    var canSaveInPlace: Bool {
        !requiresSaveAs && fileURL.flatMap(SaveFormat.init(url:)) != nil
    }
}

extension AppModel {
    /// Creates a new document in the explicitly selected storage mode.
    @discardableResult
    func createDocument(_ spec: NewDocumentSpec, pixelFormat: PixelFormat) -> EditorSession {
        var spec = spec
        // Legacy callers supplied the storage explicitly and left the spec at its RGB/8 default.
        if spec.colorMode == .rgb, spec.bitDepth == .eight { spec.bitDepth = pixelFormat.bitDepth }
        return createDocument(spec)
    }
}
