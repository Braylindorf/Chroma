// The Properties panel's frame in AppKit.
//
// AppKit sections follow the LayerRowsModel listener and update only the values that differ. The rich
// editors (adjustment, text, shape, color fill, gradient fill, pattern fill, artboard) stay SwiftUI in a nested hosting
// controller that exists only while such a layer is active, so pixel-to-pixel selection never touches SwiftUI.
//
// Layout: the active layer's sections first (Pixel Layer or the group, the kind editor,
// Layer Mask, Vector Mask), then the document's (Canvas, Rulers & Grids, Guides). Every section is a disclosure whose open state
// persists app-wide. With no active layer only the document's sections show.
import AppKit
import ChromaCore
import SwiftUI

// MARK: - SwiftUI host

struct PropertiesPanelHost: NSViewRepresentable {
    let session: EditorSession
    let app: AppModel

    func makeCoordinator() -> PropertiesController { PropertiesController(session: session, app: app) }
    func makeNSView(context: Context) -> PropertiesPanelView { context.coordinator.makeView() }
    func updateNSView(_ view: PropertiesPanelView, context: Context) {}
    static func dismantleNSView(_ view: PropertiesPanelView, coordinator: PropertiesController) { coordinator.detach() }
}

// MARK: - What the panel shows

/// Everything the AppKit part shows; equal states render identically.
struct PropertiesPanelState: Equatable {
    /// The active layer's section.
    enum Body: Equatable {
        /// No active layer: only the document's sections.
        case document(layerCount: Int)
        case pixels(PixelBounds)
        case group(name: String, children: Int, blend: String)
        /// Adjustment, text, shape, color fill, gradient fill, pattern fill or artboard: the SwiftUI editor shows it.
        case editor(LayerID, LayerKind)
    }
    var body: Body = .document(layerCount: 0)
    /// The active layer's mask: nil when it has none.
    var mask: MaskInfo?
    var vectorMask: VectorMaskInfo?
    var canvas = CanvasInfo()
    var aids = ViewAids()

    struct MaskInfo: Equatable {
        var isEnabled: Bool
        var applyReason: String?
        var paintsMask: Bool
        var settings: MaskSettingsInfo
    }

    struct VectorMaskInfo: Equatable {
        var shown: LayerRowState.MaskState
        var editReason: String?
        var rasterizeReason: String?
        var settings: MaskSettingsInfo
    }

    struct MaskSettingsInfo: Equatable {
        var layer: LayerID
        var value: MaskAdjustments
        var reason: String?
    }

    /// The Canvas section.
    struct CanvasInfo: Equatable {
        var size: IntSize = .zero
        /// Pixels per inch.
        var resolution: Double = 72
        var mode: ColorMode = .rgb
        var depth: BitDepth = .eight
        var fill: BackgroundFill = .transparent
        var unit: LengthUnit = .pixels
        var resolutionUnit: ResolutionUnit = .pixelsPerInch
        var aspectLocked = true
        /// The document's profile and why Assign and Convert are off, if they are.
        var profile = DocumentProfileFacts()
        var profileAssignReason: String?
        var profileConvertReason: String?
    }

    /// The Rulers & Grids and Guides sections.
    struct ViewAids: Equatable {
        var rulers = false
        var grid = false
        var guides = true
        var guidesLocked = false
        var smartGuides = true
        var guideStyle: GuideLineStyle = .solid
    }
}

// MARK: - Controller

@MainActor
final class PropertiesController {
    let session: EditorSession
    let app: AppModel
    let prefs: CanvasPreferences
    private var model: LayerRowsModel { session.layerRows }
    private(set) var view: PropertiesPanelView?
    private var listener: Int?
    private var observing = false
    private(set) var state = PropertiesPanelState()

    init(session: EditorSession, app: AppModel, prefs: CanvasPreferences = .shared) {
        self.session = session
        self.app = app
        self.prefs = prefs
    }

    func makeView() -> PropertiesPanelView {
        let v = PropertiesPanelView()
        v.content.wire(self)
        view = v
        listener = model.addListener { [weak self] _ in self?.refresh(force: false) }
        model.boundsViewer(true, doc: session.document)
        observing = true
        observeViewState()
        refresh(force: true)
        return v
    }

    func detach() {
        if let listener { model.removeListener(listener) }
        listener = nil
        observing = false
        model.boundsViewer(false, doc: session.document)
        view?.content.removeEditor()
    }

    /// View toggles and preferences can change from the menus and other windows: follow them (Observation, not SwiftUI).
    private func observeViewState() {
        guard observing else { return }
        withObservationTracking { [session, prefs] in
            _ = (session.showRulers, session.showGrid, session.showGuides, session.guidesLocked)
            _ = SnapPreferences.shared.settings.showsSmartGuides
            _ = (prefs.rulerUnit, prefs.resolutionUnit, prefs.guides, prefs.canvasAspectLocked)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, observing else { return }
                refresh(force: false)
                observeViewState()
            }
        }
    }

    /// The state for the model's current properties and the document's canvas facts (O(1) reads of the document).
    func makeState() -> PropertiesPanelState {
        let p = model.properties
        var s = PropertiesPanelState()
        let d = session.document
        s.canvas = .init(size: d.size, resolution: d.resolution, mode: d.colorMode, depth: d.bitDepth, fill: d.backgroundFill,
                         unit: prefs.rulerUnit, resolutionUnit: prefs.resolutionUnit, aspectLocked: prefs.canvasAspectLocked,
                         profile: model.document.profile, profileAssignReason: session.profileCommandReason(.assign),
                         profileConvertReason: session.profileCommandReason(.convert))
        s.aids = .init(rulers: session.showRulers, grid: session.showGrid, guides: session.showGuides, guidesLocked: session.guidesLocked,
                       smartGuides: SnapPreferences.shared.settings.showsSmartGuides, guideStyle: prefs.guides.style)
        guard p.layerID != nil, let layer = model.activeLayer else {
            if case .document(let n) = p.content { s.body = .document(layerCount: n) }
            return s
        }
        switch p.content {
        case .document(let n): s.body = .document(layerCount: n)
        case .pixels(let b): s.body = .pixels(b)
        case .group(let n): s.body = .group(name: layer.name, children: n, blend: layer.blendMode.displayName)
        case .adjustment, .text, .shape, .solidColor, .gradientFill, .patternFill, .artboard: s.body = .editor(layer.id, layer.kind)
        }
        if let m = layer.mask {
            let reason = session.availability.applyMask(for: layer.id)
            s.mask = .init(isEnabled: m.isEnabled, applyReason: reason, paintsMask: session.paintTarget == .mask,
                           settings: .init(layer: layer.id, value: m.adjustments,
                                           reason: d.maskAdjustmentsReason(for: layer.id, vector: false)))
        }
        if let m = layer.vectorMask {
            let a = session.availability
            s.vectorMask = .init(shown: .init(m), editReason: a.editVectorMask(for: layer.id),
                                 rasterizeReason: a.rasterizeVectorMask(for: layer.id),
                                 settings: .init(layer: layer.id, value: m.adjustments,
                                                 reason: d.maskAdjustmentsReason(for: layer.id, vector: true)))
        }
        return s
    }

    func refresh(force: Bool) {
        let s = makeState()
        guard force || s != state, let v = view else { return }
        let old = force ? nil : state
        state = s
        v.content.apply(s, old: old, controller: self)
    }

    // MARK: Layer actions (act on the layer active when used)

    private var activeID: LayerID? { model.active?.id }

    func setMaskEnabled(_ on: Bool) { if let id = activeID { session.setMaskEnabled(id, on) } }
    func invertMask() { if let id = activeID { session.invertMask(id) } }
    func selectMask() { if let id = activeID { session.selectMaskPixels(id) } }
    func applyMask() { if let id = activeID { session.applyMask(id) } }
    func deleteMask() { if let id = activeID { session.deleteMask(id) } }
    func toggleVectorMaskEnabled() { if let id = activeID { session.toggleVectorMaskEnabled(id) } }
    func toggleVectorMaskLinked() { if let id = activeID { session.toggleVectorMaskLinked(id) } }
    func selectVectorMask() { if let id = activeID { session.selectVectorMask(id) } }
    func rasterizeVectorMask() { if let id = activeID { session.rasterizeVectorMask(id) } }
    func deleteVectorMask() { if let id = activeID { session.deleteVectorMask(id) } }

    // MARK: Canvas

    /// Sets the canvas width from the field (in the ruler unit); the chain keeps the aspect ratio.
    func setCanvasWidth(_ v: Double) { setCanvasSide(v, horizontal: true) }
    func setCanvasHeight(_ v: Double) { setCanvasSide(v, horizontal: false) }

    private func setCanvasSide(_ v: Double, horizontal: Bool) {
        let size = session.document.size
        let reference = Double(horizontal ? size.width : size.height)
        let px = max(prefs.rulerUnit.toPixels(v, resolution: session.document.resolution, reference: reference).rounded(), 1)
        var new = size
        if horizontal {
            new.width = Int(px)
            if prefs.canvasAspectLocked, size.width > 0 { new.height = max(Int((px * Double(size.height) / Double(size.width)).rounded()), 1) }
        } else {
            new.height = Int(px)
            if prefs.canvasAspectLocked, size.height > 0 { new.width = max(Int((px * Double(size.width) / Double(size.height)).rounded()), 1) }
        }
        session.resizeCanvasCentered(to: new)
        refresh(force: false)
    }

    func setAspectLocked(_ on: Bool) { prefs.canvasAspectLocked = on; refresh(force: false) }
    func setOrientation(portrait: Bool) { session.setCanvasOrientation(portrait: portrait); refresh(force: false) }
    /// Resolution from the field, in the shown resolution unit.
    func setResolution(_ v: Double) { session.setResolution(prefs.resolutionUnit.toPPI(v)); refresh(force: false) }
    func setResolutionUnit(_ u: ResolutionUnit) { prefs.resolutionUnit = u; refresh(force: false) }
    func setMode(_ m: ColorMode) { session.changeMode(to: m, depth: m.clampedDepth(session.document.bitDepth)); refresh(force: false) }
    func setDepth(_ d: BitDepth) { session.changeMode(to: session.document.colorMode, depth: d); refresh(force: false) }
    func setFill(_ f: BackgroundFill) { session.setBackgroundFill(f); refresh(force: false) }
    func assignProfile() { session.activeDialog = .colorProfile(convert: false) }
    func convertProfile() { session.activeDialog = .colorProfile(convert: true) }
    func showColorSettings() { ColorSettingsWindow.show(app) }

    // MARK: Rulers, grid, guides

    func setRulers(_ on: Bool) { session.showRulers = on; refresh(force: false) }
    func setGrid(_ on: Bool) { session.showGrid = on; refresh(force: false) }
    func setRulerUnit(_ u: LengthUnit) { prefs.rulerUnit = u; refresh(force: false) }
    func setGuides(_ on: Bool) { session.showGuides = on; refresh(force: false) }
    func setGuidesLocked(_ on: Bool) { session.guidesLocked = on; refresh(force: false) }
    func setSmartGuides(_ on: Bool) {
        SnapPreferences.shared.settings.showsSmartGuides = on
        if on { session.showExtras = true }
        refresh(force: false)
    }
    func setGuideStyle(_ s: GuideLineStyle) { prefs.guides.style = s; refresh(force: false) }
    func showGridPreferences() { app.showSettings(.unitsAndGrid) }
}

// MARK: - Views

/// Scroll view on the surface color with the sections inside.
final class PropertiesPanelView: NSView {
    let scroll = NSScrollView()
    let content = PropertiesContentView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        scroll.documentView = content
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        addSubview(scroll)
        content.onHeightChange = { [weak self] in self?.needsLayout = true }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Theme.NS.surface.cgColor }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsLayout = true }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let w = scroll.contentSize.width
        content.frame = CGRect(x: 0, y: 0, width: w, height: max(content.height(for: w), scroll.contentSize.height))
    }
}

/// Identifiers of the collapsible sections (their open state persists under these names).
enum PropertiesSection: String, CaseIterable {
    case layer, mask, vectorMask, canvas, rulers, guides
}

/// The sections, laid out top to bottom by hand.
final class PropertiesContentView: NSView {
    var onHeightChange: (() -> Void)?
    private weak var controller: PropertiesController?
    private var prefs: CanvasPreferences { controller?.prefs ?? .shared }

    // Headers
    private(set) var headers: [PropertiesSection: DisclosureHeaderView] = [
        .layer: DisclosureHeaderView("Pixel Layer"), .mask: DisclosureHeaderView("Layer Mask"),
        .vectorMask: DisclosureHeaderView("Vector Mask"),
        .canvas: DisclosureHeaderView("Canvas"), .rulers: DisclosureHeaderView("Rulers & Grids"),
        .guides: DisclosureHeaderView("Guides"),
    ]
    private var dividers: [NSView] = []

    // Pixel layer / group
    private let pixelPosition = FactRowView("Position")
    private let pixelSize = FactRowView("Size")
    private let pixelEmpty = NSTextField.panelLabel("This layer is empty.", font: Theme.NS.textBody, color: Theme.NS.muted)
    private let groupChildren = FactRowView("Layers inside")
    private let groupBlend = FactRowView("Blend mode")

    // Mask
    private let maskOn = ChromaCheckboxView("Mask on")
    private let maskInvert = ChromaButtonView("Invert")
    private let maskSelect = ChromaButtonView("Select")
    private let maskApply = ChromaButtonView("Apply")
    private let maskDelete = ChromaButtonView("Delete Mask", kind: .ghost)
    private let maskHint = NSTextField.panelLabel("Painting edits the mask. Black hides, white reveals.", font: Theme.NS.textLabel, color: Theme.NS.muted)

    // Vector mask
    private let vectorOn = ChromaCheckboxView("Mask on")
    private let vectorLinked = ChromaCheckboxView("Link to layer")
    private let vectorSelect = ChromaButtonView("Select")
    private let vectorRasterize = ChromaButtonView("Rasterize")
    private let vectorDelete = ChromaButtonView("Delete Mask", kind: .ghost)

    private let pixelSettings = MaskSettingsPanelState(vector: false)
    private let vectorSettings = MaskSettingsPanelState(vector: true)
    private lazy var pixelSettingsHost = NSHostingView(rootView: MaskSettingsPanel(state: pixelSettings))
    private lazy var vectorSettingsHost = NSHostingView(rootView: MaskSettingsPanel(state: vectorSettings))

    // Canvas
    private let widthLabel = NSTextField.panelLabel("W", font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let heightLabel = NSTextField.panelLabel("H", font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let resolutionLabel = NSTextField.panelLabel("Resolution", font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let modeLabel = NSTextField.panelLabel("Mode", font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let fillLabel = NSTextField.panelLabel("Fill", font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let profileLabel = NSTextField.panelLabel("Profile", font: Theme.NS.textLabel, color: Theme.NS.muted)
    let profileMenu = ProfilePullDownView()
    private let profileNote = NSTextField.panelLabel("", font: Theme.NS.textLabel, color: Theme.NS.muted)
    let widthField = UnitFieldView(name: "Canvas width")
    let heightField = UnitFieldView(name: "Canvas height")
    let chain = IconButton(size: Theme.hitMin)
    private let bracket = ChainBracketView()
    let portrait = IconButton(size: Theme.hitMin)
    let landscape = IconButton(size: Theme.hitMin)
    let resolutionField = UnitFieldView(name: "Resolution")
    let resolutionUnit = MenuPopUpView(name: "Resolution unit")
    let modePopup = MenuPopUpView(name: "Color mode")
    let depthPopup = MenuPopUpView(name: "Bits per channel")
    let fillPopup = MenuPopUpView(name: "Background fill")
    let fillSwatch = ColorSwatchView(name: "Background fill color")
    private var fillPopover: NSPopover?

    // Rulers & Grids
    let rulersButton = IconButton(size: Theme.hitMin)
    let gridButton = IconButton(size: Theme.hitMin)
    let gridPrefsButton = IconButton(size: Theme.hitMin)
    let unitPopup = MenuPopUpView(name: "Ruler units")

    // Guides
    let guidesButton = IconButton(size: Theme.hitMin)
    let lockGuidesButton = IconButton(size: Theme.hitMin)
    let smartGuidesButton = IconButton(size: Theme.hitMin)
    let guideStylePopup = MenuPopUpView(name: "Guide style")

    private var iconButtons: [IconButton] {
        [chain, portrait, landscape, rulersButton, gridButton, gridPrefsButton, guidesButton, lockGuidesButton, smartGuidesButton]
    }
    private var canvasViews: [NSView] {
        [widthLabel, heightLabel, resolutionLabel, modeLabel, fillLabel, widthField, heightField, chain, bracket, portrait, landscape,
         resolutionField, resolutionUnit, modePopup, depthPopup, fillPopup, fillSwatch, profileLabel, profileMenu]
    }
    private var rulerViews: [NSView] { [rulersButton, gridButton, gridPrefsButton, unitPopup] }
    private var guideViews: [NSView] { [guidesButton, lockGuidesButton, smartGuidesButton, guideStylePopup] }
    private var layerViews: [NSView] { [pixelPosition, pixelSize, pixelEmpty, groupChildren, groupBlend] }
    private var maskViews: [NSView] { [maskOn, maskInvert, maskSelect, maskApply, maskDelete, maskHint, pixelSettingsHost] + vectorMaskViews }
    private var vectorMaskViews: [NSView] { [vectorOn, vectorLinked, vectorSelect, vectorRasterize, vectorDelete, vectorSettingsHost] }

    /// The SwiftUI editor for adjustment, text, shape, color-fill, gradient-fill, pattern-fill and artboard layers (only while one is active).
    private var editor: NSHostingController<AnyView>?
    private var editorFor: LayerID?
    private var state = PropertiesPanelState()
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for v in Array(headers.values) + layerViews + maskViews + canvasViews + rulerViews + guideViews + [profileNote] {
            v.isHidden = true
            addSubview(v)
        }
        profileNote.lineBreakMode = .byWordWrapping
        profileNote.maximumNumberOfLines = 0
        maskHint.lineBreakMode = .byWordWrapping
        maskHint.maximumNumberOfLines = 0
        configureButtons()
        nameMaskControls()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Both mask sections can show at once, so each control's name says which mask it acts on.
    private func nameMaskControls() {
        for (v, name) in [(maskOn, "Layer mask on"), (maskInvert, "Invert layer mask"), (maskSelect, "Select layer mask"),
                          (maskApply, "Apply layer mask"), (maskDelete, "Delete layer mask"), (vectorOn, "Vector mask on"),
                          (vectorLinked, "Link vector mask to layer"), (vectorSelect, "Select vector mask"),
                          (vectorRasterize, "Rasterize vector mask"), (vectorDelete, "Delete vector mask")] as [(NSView, String)] {
            v.setAccessibilityLabel(name)
        }
        vectorOn.help = "Turn the vector mask on or off"
        vectorLinked.help = "Move and transform the mask with its layer"
        vectorSelect.help = "Select the mask’s shape"
        vectorRasterize.help = "Combine it with the layer mask as pixels"
        vectorDelete.help = "Remove the vector mask"
    }

    private func configureButtons() {
        func icon(_ b: IconButton, _ symbol: String, _ name: String) {
            b.setSymbol(symbol, size: 13)
            b.setAccessibilityLabel(name)
            b.toolTip = name
        }
        icon(chain, "link", "Link width and height")
        icon(portrait, "rectangle.portrait", "Portrait")
        icon(landscape, "rectangle", "Landscape")
        icon(rulersButton, "ruler", "Rulers (⌘R)")
        icon(gridButton, "grid", "Grid (⌘')")
        icon(gridPrefsButton, "gearshape", "Grid & Guides Settings…")
        icon(guidesButton, "squareshape.dotted.split.2x2", "Guides (⌘;)")
        icon(lockGuidesButton, "lock", "Lock Guides (⌥⌘;)")
        icon(smartGuidesButton, "align.vertical.center", "Smart Guides")
        widthField.setAccessibilityElement(false)
        heightField.setAccessibilityElement(false)
        resolutionField.setAccessibilityElement(false)
        resolutionUnit.setItems(ResolutionUnit.allCases.map { ($0.rawValue, $0.label) })
        modePopup.setItems(ColorMode.allCases.map { ($0.rawValue, $0.displayName) })
        unitPopup.setItems(LengthUnit.allCases.map { ($0.rawValue, $0.label) })
        guideStylePopup.setItems(GuideLineStyle.allCases.map { ($0.rawValue, "\($0.label) Lines") })
        fillPopup.setItems([("white", "White"), ("black", "Black"), ("transparent", "Transparent"), (nil, ""),
                            ("custom", "Custom")])
        fillPopup.toolTip = "Background fill: replaces the Background layer's pixels"
    }

    func wire(_ c: PropertiesController) {
        controller = c
        for s in PropertiesSection.allCases {
            let h = headers[s]
            h?.setOpen(c.prefs.isSectionOpen(s.rawValue), animated: false)
            h?.onToggle = { [weak self, weak c] open in
                c?.prefs.setSectionOpen(s.rawValue, open)
                self?.sectionsChanged()
            }
        }
        for controls in [pixelSettings, vectorSettings] {
            let vector = controls.vector
            controls.edit = { [weak c] field, value, layer, commit in
                c?.session.setMaskAdjustment(field, value: value, for: layer, vector: vector, commit: commit)
            }
        }
        maskOn.onToggle = { [weak c] on in c?.setMaskEnabled(on) }
        maskInvert.action = { [weak c] in c?.invertMask() }
        maskSelect.action = { [weak c] in c?.selectMask() }
        maskApply.action = { [weak c] in c?.applyMask() }
        maskDelete.action = { [weak c] in c?.deleteMask() }
        vectorOn.onToggle = { [weak c] _ in c?.toggleVectorMaskEnabled() }
        vectorLinked.onToggle = { [weak c] _ in c?.toggleVectorMaskLinked() }
        vectorSelect.action = { [weak c] in c?.selectVectorMask() }
        vectorRasterize.action = { [weak c] in c?.rasterizeVectorMask() }
        vectorDelete.action = { [weak c] in c?.deleteVectorMask() }

        widthField.onCommit = { [weak c] v in c?.setCanvasWidth(v) }
        heightField.onCommit = { [weak c] v in c?.setCanvasHeight(v) }
        chain.action = { [weak self, weak c] in guard let self else { return }; c?.setAspectLocked(!state.canvas.aspectLocked) }
        portrait.action = { [weak c] in c?.setOrientation(portrait: true) }
        landscape.action = { [weak c] in c?.setOrientation(portrait: false) }
        resolutionField.onCommit = { [weak c] v in c?.setResolution(v) }
        resolutionUnit.onSelect = { [weak c] id in if let u = ResolutionUnit(rawValue: id) { c?.setResolutionUnit(u) } }
        modePopup.onSelect = { [weak c] id in if let m = ColorMode(rawValue: id) { c?.setMode(m) } }
        depthPopup.onSelect = { [weak c] id in if let d = Int(id).flatMap(BitDepth.init(rawValue:)) { c?.setDepth(d) } }
        fillPopup.onSelect = { [weak self, weak c] id in
            switch id {
            case "white": c?.setFill(.white)
            case "black": c?.setFill(.black)
            case "transparent": c?.setFill(.transparent)
            default: self?.showFillPicker()
            }
            self?.syncFillPopup()
        }
        fillSwatch.action = { [weak self] in self?.showFillPicker() }
        profileMenu.onAssign = { [weak c] in c?.assignProfile() }
        profileMenu.onConvert = { [weak c] in c?.convertProfile() }
        profileMenu.onSettings = { [weak c] in c?.showColorSettings() }

        rulersButton.action = { [weak self, weak c] in guard let self else { return }; c?.setRulers(!state.aids.rulers) }
        gridButton.action = { [weak self, weak c] in guard let self else { return }; c?.setGrid(!state.aids.grid) }
        gridPrefsButton.action = { [weak c] in c?.showGridPreferences() }
        unitPopup.onSelect = { [weak c] id in if let u = LengthUnit(rawValue: id) { c?.setRulerUnit(u) } }
        guidesButton.action = { [weak self, weak c] in guard let self else { return }; c?.setGuides(!state.aids.guides) }
        lockGuidesButton.action = { [weak self, weak c] in guard let self else { return }; c?.setGuidesLocked(!state.aids.guidesLocked) }
        smartGuidesButton.action = { [weak self, weak c] in guard let self else { return }; c?.setSmartGuides(!state.aids.smartGuides) }
        guideStylePopup.onSelect = { [weak c] id in if let s = GuideLineStyle(rawValue: id) { c?.setGuideStyle(s) } }
    }

    /// Whether a section is expanded.
    func isOpen(_ s: PropertiesSection) -> Bool { headers[s]?.isOpen ?? true }

    private func sectionsChanged() {
        applyVisibility()
        needsLayout = true
        onHeightChange?()
    }

    // MARK: Apply

    func apply(_ s: PropertiesPanelState, old: PropertiesPanelState?, controller: PropertiesController) {
        state = s
        // Layer section
        switch s.body {
        case .document:
            removeEditor()
        case .pixels(let b):
            headers[.layer]?.title = "Pixel Layer"
            let unit = s.canvas.unit, res = s.canvas.resolution, size = s.canvas.size
            switch b {
            case .bounds(let r):
                pixelPosition.set("\(Self.length(r.x, unit, res, size.width)), \(Self.length(r.y, unit, res, size.height)) \(unit.suffix)")
                pixelSize.set("\(Self.length(r.width, unit, res, size.width)) × \(Self.length(r.height, unit, res, size.height)) \(unit.suffix)")
            case .measuring:
                // Same rows while measuring, so the panel doesn't jump.
                pixelPosition.set("–")
                pixelSize.set("–")
            case .empty: break
            }
            removeEditor()
        case .group(let name, let n, let blend):
            headers[.layer]?.title = name
            groupChildren.set("\(n)")
            groupBlend.set(blend)
            removeEditor()
        case .editor(let id, _):
            showEditor(id, controller: controller)
        }
        if old?.mask?.settings != s.mask?.settings {
            pixelSettings.update(s.mask?.settings)
        }
        if old?.vectorMask?.settings != s.vectorMask?.settings {
            vectorSettings.update(s.vectorMask?.settings)
        }
        if let m = s.mask {
            maskOn.setOn(m.isEnabled, animated: old?.mask != nil)
            maskApply.setEnabled(m.applyReason == nil, reason: m.applyReason)
        }
        if let m = s.vectorMask {
            for (box, on) in [(vectorOn, m.shown.isEnabled), (vectorLinked, m.shown.isLinked)] {
                box.setOn(on, animated: old?.vectorMask != nil)
                box.setEnabled(m.editReason == nil, reason: m.editReason)
            }
            vectorRasterize.setEnabled(m.rasterizeReason == nil, reason: m.rasterizeReason)
            vectorDelete.setEnabled(m.editReason == nil, reason: m.editReason)
        }
        applyCanvas(s.canvas)
        applyAids(s.aids, unit: s.canvas.unit)
        applyVisibility()
        needsLayout = true
        onHeightChange?()
    }

    /// A length in `unit` for a readout (no suffix).
    static func length(_ px: Int, _ unit: LengthUnit, _ resolution: Double, _ reference: Int) -> String {
        NumberText.format(unit.fromPixels(Double(px), resolution: resolution, reference: Double(reference)), precision: unit.precision)
    }

    private func applyCanvas(_ c: PropertiesPanelState.CanvasInfo) {
        let u = c.unit, res = c.resolution
        let w = Double(c.size.width), h = Double(c.size.height)
        func range(_ ref: Double) -> ClosedRange<Double> {
            let lo = u.fromPixels(1, resolution: res, reference: ref), hi = u.fromPixels(maxDocumentSide, resolution: res, reference: ref)
            return NumberText.quantize(lo, precision: u.precision)...max(hi, lo)
        }
        let geometryReason = InkOperation.canvasSize.reason(mode: c.mode, depth: c.depth)
        widthField.show(NumberText.quantize(u.fromPixels(w, resolution: res, reference: w), precision: u.precision),
                        precision: u.precision, unit: u.suffix, range: range(w), enabled: geometryReason == nil, reason: geometryReason)
        heightField.show(NumberText.quantize(u.fromPixels(h, resolution: res, reference: h), precision: u.precision),
                         precision: u.precision, unit: u.suffix, range: range(h), enabled: geometryReason == nil, reason: geometryReason)
        chain.isSelected = c.aspectLocked
        chain.setAccessibilityValue(c.aspectLocked ? "On" : "Off")
        chain.toolTip = c.aspectLocked ? "Width and height are linked. Click to unlink." : "Link width and height"
        let square = c.size.width == c.size.height
        portrait.isSelected = c.size.height > c.size.width
        landscape.isSelected = c.size.width > c.size.height
        for (b, name, on) in [(portrait, "Portrait", portrait.isSelected), (landscape, "Landscape", landscape.isSelected)] {
            b.isEnabled = !square && geometryReason == nil
            b.toolTip = square ? "The canvas is square: change its width or height first." : (on ? "\(name) (current)" : "Switch to \(name.lowercased()): swaps width and height")
            b.setAccessibilityValue(on ? "Selected" : "")
            if let geometryReason { b.toolTip = geometryReason }
            b.setAccessibilityHelp(b.toolTip)
        }
        let ru = c.resolutionUnit
        resolutionField.show(NumberText.quantize(ru.fromPPI(res), precision: 2), precision: 2, unit: "",
                             range: NumberText.quantize(ru.fromPPI(1), precision: 2)...ru.fromPPI(30_000))
        resolutionField.accessibilityName = "Resolution, \(ru.label)"
        resolutionUnit.select(id: ru.rawValue)
        modePopup.select(id: c.mode.rawValue)
        depthPopup.setItems(c.mode.supportedDepths.map { ("\($0.rawValue)", $0.shortName) })
        depthPopup.autoenablesItems = false
        depthPopup.select(id: "\(c.depth.rawValue)")
        depthPopup.isEnabled = c.mode.supportedDepths.count > 1
        depthPopup.toolTip = depthPopup.isEnabled ? "Bits per channel" : "\(c.mode.displayName) has one depth: \(c.depth.displayName)."
        fillPopup.isEnabled = c.mode != .cmyk
        fillPopup.toolTip = c.mode == .cmyk ? "Use Edit ▸ Fill to choose native CMYK inks." : "Replace the Background layer’s pixels"
        syncFillPopup()
        fillSwatch.colors = c.profile.interface.stored
        if case .color(let col) = c.fill { fillSwatch.color = col } else { fillSwatch.color = nil }
        profileMenu.show(c.profile, assignReason: c.profileAssignReason, convertReason: c.profileConvertReason)
        profileNote.stringValue = c.profile.note ?? ""
    }

    private func syncFillPopup() {
        let id: String = switch state.canvas.fill {
        case .transparent: "transparent"
        case .white: "white"
        case .black: "black"
        case .color: "custom"
        }
        fillPopup.select(id: id)
    }

    private func applyAids(_ a: PropertiesPanelState.ViewAids, unit: LengthUnit) {
        func toggle(_ b: IconButton, _ on: Bool) {
            b.isSelected = on
            b.setAccessibilityValue(on ? "On" : "Off")
        }
        toggle(rulersButton, a.rulers)
        toggle(gridButton, a.grid)
        toggle(guidesButton, a.guides)
        toggle(lockGuidesButton, a.guidesLocked)
        lockGuidesButton.setSymbol(a.guidesLocked ? "lock.fill" : "lock", size: 13)
        toggle(smartGuidesButton, a.smartGuides)
        unitPopup.select(id: unit.rawValue)
        guideStylePopup.select(id: a.guideStyle.rawValue)
    }

    private func applyVisibility() {
        var show = Set<ObjectIdentifier>()
        func on(_ vs: [NSView]) { vs.forEach { show.insert(ObjectIdentifier($0)) } }
        switch state.body {
        case .pixels(let b):
            on([headers[.layer]!])
            if isOpen(.layer) { on(b == .empty ? [pixelEmpty] : [pixelPosition, pixelSize]) }
        case .group:
            on([headers[.layer]!])
            if isOpen(.layer) { on([groupChildren, groupBlend]) }
        case .document, .editor: break
        }
        if let m = state.mask {
            on([headers[.mask]!])
            if isOpen(.mask) {
                on([maskOn, maskInvert, maskSelect, maskApply, maskDelete, pixelSettingsHost])
                if m.paintsMask { on([maskHint]) }
            }
        }
        if state.vectorMask != nil {
            on([headers[.vectorMask]!])
            if isOpen(.vectorMask) { on(vectorMaskViews) }
        }
        on([headers[.canvas]!, headers[.rulers]!, headers[.guides]!])
        if isOpen(.canvas) {
            on(canvasViews)
            if state.canvas.profile.note != nil { on([profileNote]) }
        }
        if isOpen(.rulers) { on(rulerViews) }
        if isOpen(.guides) { on(guideViews) }
        for v in Array(headers.values) + layerViews + maskViews + canvasViews + rulerViews + guideViews + [profileNote] {
            let hidden = !show.contains(ObjectIdentifier(v))
            if v.isHidden != hidden { v.isHidden = hidden }
        }
    }

    // MARK: Fill picker

    private func showFillPicker() {
        if let p = fillPopover, p.isShown { p.close(); return }
        let start: RGBA = if case .color(let c) = state.canvas.fill { c } else { .white }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = NSHostingController(rootView: FillColorPopover(initial: start) { [weak self] c in
            self?.controller?.setFill(.color(c))
        }.environment(\.documentColors, state.canvas.profile.interface.stored))
        fillPopover = p
        p.show(relativeTo: fillSwatch.bounds, of: fillSwatch, preferredEdge: .maxY)
    }

    // MARK: Editor

    private func showEditor(_ id: LayerID, controller: PropertiesController) {
        if editor == nil {
            let host = NSHostingController(rootView: AnyView(EmptyView()))
            host.sizingOptions = [.intrinsicContentSize]
            host.view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(host.view)
            editor = host
            NotificationCenter.default.addObserver(self, selector: #selector(editorResized), name: NSView.frameDidChangeNotification, object: host.view)
        }
        guard editorFor != id, let editor else { return }
        editorFor = id
        // Each layer gets its own editor. The editor observes its model in its own SwiftUI graph.
        editor.rootView = AnyView(KindEditor(model: controller.session.layerRows)
            .id(id)
            .environment(controller.session)
            .environment(controller.app)
            .environment(controller.prefs))
        editor.view.isHidden = false
    }

    @objc private func editorResized() { onHeightChange?() }

    /// Whether the SwiftUI editor exists (tests).
    var hasEditor: Bool { editor != nil }

    func removeEditor() {
        guard let editor else { return }
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: editor.view)
        editor.view.removeFromSuperview()
        self.editor = nil
        editorFor = nil
    }

    // MARK: Hover (one tracking area for every icon button)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) { hover(convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }
    private func hover(_ p: CGPoint?) {
        for b in iconButtons { b.isHovered = p.map { !b.isHidden && b.frame.contains($0) } ?? false }
    }

    // MARK: Layout

    private var maskFirst: Bool { state.mask?.paintsMask == true }
    private static let rowGap = Theme.space1
    private static let popupHeight: CGFloat = 24

    /// Lays out (or measures, when `apply` is false) the sections for `width`; returns the content height.
    @discardableResult
    private func place(width: CGFloat, apply: Bool) -> CGFloat {
        let pad = Theme.space3, inner = max(width - pad * 2, 0)
        var y = Theme.space1
        var dividerIndex = 0
        var first = true
        func put(_ v: NSView, x: CGFloat = pad, y vy: CGFloat? = nil, w: CGFloat? = nil, h: CGFloat) {
            if apply { v.frame = CGRect(x: x, y: vy ?? y, width: w ?? inner, height: h) }
        }
        func divider() {
            if dividerIndex == dividers.count {
                let d = DividerView()
                addSubview(d)
                dividers.append(d)
            }
            let d = dividers[dividerIndex]
            dividerIndex += 1
            if apply { d.frame = CGRect(x: 0, y: y.rounded(), width: width, height: 1); d.isHidden = false }
            y += 1
        }
        /// A collapsible section: divider (after the first), header, then the body when open.
        func section(_ id: PropertiesSection, body: () -> Void) {
            if !first { divider() }
            first = false
            guard let h = headers[id] else { return }
            put(h, h: Theme.rowHeight)
            y += Theme.rowHeight
            if h.isOpen {
                body()
                y += Theme.space3
            }
        }
        func facts(_ rows: [FactRowView]) {
            for (i, r) in rows.enumerated() {
                if i > 0 { y += Theme.space2 }
                put(r, h: r.height)
                y += r.height
            }
            y += Theme.space1
        }
        func buttons(_ bs: [ChromaButtonView]) {
            var x = pad
            for b in bs {
                let w = b.intrinsicContentSize.width
                put(b, x: x, w: w, h: Theme.hitMin)
                x += w + Theme.space2
            }
            y += Theme.hitMin
        }
        func maskSliders(_ host: NSHostingView<MaskSettingsPanel>) {
            let height = ceil(host.fittingSize.height)
            put(host, h: height)
            y += height + Theme.space2
        }
        func maskSection() {
            guard state.mask != nil else { return }
            section(.mask) {
                put(maskOn, w: maskOn.intrinsicContentSize.width, h: Theme.hitMin); y += Theme.hitMin + Theme.space2
                maskSliders(pixelSettingsHost)
                buttons([maskInvert, maskSelect, maskApply]); y += Theme.space2
                put(maskDelete, w: maskDelete.intrinsicContentSize.width, h: Theme.hitMin); y += Theme.hitMin
                if !maskHint.isHidden {
                    y += Theme.space2
                    let h = ceil(maskHint.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: inner + 4, height: 1000)).height ?? 14)
                    put(maskHint, x: pad - 2, w: inner + 4, h: h)
                    y += h
                }
            }
        }

        if maskFirst { maskSection() }
        switch state.body {
        case .pixels(let b):
            section(.layer) {
                if b == .empty {
                    let s = pixelEmpty.singleLineSize
                    put(pixelEmpty, x: pad - 2, w: inner + 4, h: ceil(s.height))
                    y += ceil(s.height)
                } else {
                    facts([pixelPosition, pixelSize])
                }
            }
        case .group:
            section(.layer) { facts([groupChildren, groupBlend]) }
        case .editor:
            if let editor {
                first = false
                y += Theme.space2
                let h = ceil(editor.sizeThatFits(in: CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
                put(editor.view, h: h)
                y += h + Theme.space3
            }
        case .document:
            break
        }
        if !maskFirst { maskSection() }
        if state.vectorMask != nil {
            section(.vectorMask) {
                for box in [vectorOn, vectorLinked] { put(box, w: box.intrinsicContentSize.width, h: Theme.hitMin); y += Theme.hitMin }
                y += Theme.space2
                maskSliders(vectorSettingsHost)
                buttons([vectorSelect, vectorRasterize]); y += Theme.space2
                put(vectorDelete, w: vectorDelete.intrinsicContentSize.width, h: Theme.hitMin); y += Theme.hitMin
            }
        }

        section(.canvas) { placeCanvas(pad: pad, inner: inner, y: &y, apply: apply) }
        section(.rulers) { placeToolRow([rulersButton, gridButton, gridPrefsButton], popup: unitPopup, pad: pad, inner: inner, y: &y, apply: apply) }
        section(.guides) { placeToolRow([guidesButton, lockGuidesButton, smartGuidesButton], popup: guideStylePopup, pad: pad, inner: inner, y: &y, apply: apply) }

        if apply { for d in dividers[dividerIndex...] { d.isHidden = true } }
        return y + Theme.space2
    }

    /// Canvas: W/H fields with the chain between them and the orientation pair, then Resolution, Mode and Fill rows.
    private func placeCanvas(pad: CGFloat, inner: CGFloat, y: inout CGFloat, apply: Bool) {
        let row = Theme.rowHeight, gap = Self.rowGap
        let labels = [widthLabel, heightLabel, resolutionLabel, modeLabel, fillLabel, profileLabel]
        let labelW = ceil(labels.map { $0.singleLineSize.width }.max() ?? 0) - 4 + Theme.space2
        let x0 = pad + labelW
        let pairW = Theme.hitMin * 2 + 2
        let chainGap: CGFloat = Theme.space2
        let fieldW = max(inner - labelW - chainGap - Theme.hitMin - Theme.space2 - pairW, 48)
        func label(_ l: NSTextField, _ ry: CGFloat) {
            let s = l.singleLineSize
            if apply { l.frame = CGRect(x: pad - 2, y: ry + ((row - s.height) / 2).rounded(), width: ceil(s.width), height: ceil(s.height)) }
        }
        let top = y
        label(widthLabel, top)
        label(heightLabel, top + row + gap)
        if apply {
            widthField.frame = CGRect(x: x0, y: top, width: fieldW, height: row)
            heightField.frame = CGRect(x: x0, y: top + row + gap, width: fieldW, height: row)
            let cx = x0 + fieldW + chainGap
            let cy = top + ((row * 2 + gap - Theme.hitMin) / 2).rounded()
            chain.frame = CGRect(x: cx, y: cy, width: Theme.hitMin, height: Theme.hitMin)
            bracket.frame = CGRect(x: x0 + fieldW + 2, y: top + row / 2, width: chainGap + Theme.hitMin / 2 - 2, height: row + gap)
            bracket.gap = (cy - (top + row / 2), cy + Theme.hitMin - (top + row / 2))
            let px = pad + inner - pairW
            portrait.frame = CGRect(x: px, y: cy, width: Theme.hitMin, height: Theme.hitMin)
            landscape.frame = CGRect(x: px + Theme.hitMin + 2, y: cy, width: Theme.hitMin, height: Theme.hitMin)
        }
        y = top + row * 2 + gap + gap

        // Resolution [field] [unit]
        label(resolutionLabel, y)
        let resW: CGFloat = 64
        if apply {
            resolutionField.frame = CGRect(x: x0, y: y, width: resW, height: row)
            placePopup(resolutionUnit, x: x0 + resW + Theme.space2, y: y, w: inner - labelW - resW - Theme.space2)
        }
        y += row + gap

        // Mode [mode] [depth]
        label(modeLabel, y)
        let rest = inner - labelW
        let depthW = min(max(rest * 0.38, 64), 90)
        if apply {
            placePopup(modePopup, x: x0, y: y, w: rest - depthW - Theme.space2)
            placePopup(depthPopup, x: x0 + rest - depthW, y: y, w: depthW)
        }
        y += row + gap

        // Profile [pull-down with the profile's name], then a note when it was assumed or untagged
        label(profileLabel, y)
        if apply { placePopup(profileMenu, x: x0, y: y, w: rest) }
        y += row + gap
        if !profileNote.isHidden {
            let w = rest + 4
            let h = ceil(profileNote.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 1000)).height ?? 14)
            if apply { profileNote.frame = CGRect(x: x0 - 2, y: y, width: w, height: h) }
            y += h + gap
        }

        // Fill [menu] [swatch]
        label(fillLabel, y)
        let swatchW: CGFloat = 44
        if apply {
            placePopup(fillPopup, x: x0, y: y, w: rest - swatchW - Theme.space1)
            fillSwatch.frame = CGRect(x: x0 + rest - swatchW, y: y, width: swatchW, height: row)
        }
        y += row
    }

    /// Three icon toggles and a pop-up on the right (Rulers & Grids, Guides).
    private func placeToolRow(_ bs: [IconButton], popup: MenuPopUpView, pad: CGFloat, inner: CGFloat, y: inout CGFloat, apply: Bool) {
        let s = Theme.hitMin
        if apply {
            var x = pad - Theme.space1
            for b in bs { b.frame = CGRect(x: x, y: y, width: s, height: s); x += s + 2 }
            let pw = min(max(inner - (x - pad) - Theme.space3, 96), 150)
            placePopup(popup, x: pad + inner - pw, y: y, w: pw)
        }
        y += s
    }

    private func placePopup(_ p: NSPopUpButton, x: CGFloat, y: CGFloat, w: CGFloat) {
        let h = p.intrinsicContentSize.height
        p.frame = CGRect(x: x, y: y + ((Theme.rowHeight - h) / 2).rounded(), width: max(w, 40), height: h)
    }

    func height(for width: CGFloat) -> CGFloat { place(width: width, apply: false) }

    override func layout() {
        super.layout()
        place(width: bounds.width, apply: true)
    }
}

/// A 1 pt divider between sections in the line color.
private final class DividerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Theme.NS.line.cgColor }
}

/// The bracket joining the W and H fields to the chain button between them.
private final class ChainBracketView: NSView {
    /// Where the chain button interrupts the vertical stroke (top and bottom, in this view's coordinates).
    var gap: (CGFloat, CGFloat) = (0, 0) { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath()
        let x = bounds.maxX - 0.5
        p.move(to: CGPoint(x: 0, y: 0.5)); p.line(to: CGPoint(x: x, y: 0.5)); p.line(to: CGPoint(x: x, y: max(gap.0 - 2, 0.5)))
        p.move(to: CGPoint(x: 0, y: bounds.maxY - 0.5)); p.line(to: CGPoint(x: x, y: bounds.maxY - 0.5))
        p.line(to: CGPoint(x: x, y: min(gap.1 + 2, bounds.maxY - 0.5)))
        p.lineWidth = 1
        Theme.NS.lineStrong.setStroke()
        p.stroke()
    }
}

/// The SwiftUI editor for the active adjustment, text, shape, color-fill, gradient-fill, pattern-fill or artboard layer.
struct KindEditor: View {
    let model: LayerRowsModel

    var body: some View {
        let props = model.properties
        // The editors' sections were siblings in the panel's 16 pt stack; keep that spacing.
        VStack(alignment: .leading, spacing: Theme.space4) {
            if props.layerID != nil, let layer = model.activeLayer {
                PropertiesEditors.content(for: layer)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Layer colors are kept in the document: show them as its canvas does.
        .environment(\.documentColors, model.document.profile.interface.stored)
    }
}

/// The Canvas section's profile control: a pull-down titled with the document's profile that opens Assign
/// Profile, Convert to Profile and Color Settings.
final class ProfilePullDownView: NSPopUpButton {
    var onAssign: (() -> Void)?
    var onConvert: (() -> Void)?
    var onSettings: (() -> Void)?
    private let titleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let assign = NSMenuItem(title: "Assign Profile…", action: #selector(chose(_:)), keyEquivalent: "")
    private let convert = NSMenuItem(title: "Convert to Profile…", action: #selector(chose(_:)), keyEquivalent: "")
    private let settings = NSMenuItem(title: "Color Settings…", action: #selector(chose(_:)), keyEquivalent: "")

    init() {
        super.init(frame: .zero, pullsDown: true)
        font = Theme.NS.textBody
        (cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [assign, convert, settings] { item.target = self }
        menu.items = [titleItem, assign, convert, .separator(), settings]
        self.menu = menu
        setAccessibilityLabel("Color profile")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ facts: DocumentProfileFacts, assignReason: String?, convertReason: String?) {
        let title = facts.label.isEmpty ? "None" : facts.label
        if titleItem.title != title { titleItem.title = title; setTitle(title) }
        assign.isEnabled = assignReason == nil
        assign.toolTip = assignReason
        convert.isEnabled = convertReason == nil
        convert.toolTip = convertReason
        toolTip = (facts.note.map { $0 + " " } ?? "") + (assignReason ?? "Assign or convert the document’s color profile.")
        setAccessibilityValue(title)
        setAccessibilityHelp(toolTip)
    }

    @objc private func chose(_ item: NSMenuItem) {
        if item === assign { onAssign?() } else if item === convert { onConvert?() } else if item === settings { onSettings?() }
    }
}

private extension MaskSettingsPanelState {
    func update(_ state: PropertiesPanelState.MaskSettingsInfo?) {
        layer = state?.layer
        settings = state?.value ?? .standard
        reason = state?.reason
    }
}
