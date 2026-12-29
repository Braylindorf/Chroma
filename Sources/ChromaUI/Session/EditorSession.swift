// CONTRACT. Public members are a contract other UI code calls; add freely, but don't rename or
// remove. Panels and dialogs that need new operations add them in an extension file in their own folder (e.g.
// Panels/EditorSession+Panels.swift).
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import Foundation
import Observation

/// One open document: its live state, history, active tool and view. Implements `ToolContext`.
///
/// Observation: `document` is deliberately *not* observed (tools mutate it on every brush dab).
/// SwiftUI views read `snapshot` (or touch `structureRevision`) so they refresh on commits,
/// undo/redo and layer changes only. Pixel-derived views (thumbnails, histogram, navigator) also
/// read `pixelRevision`, which is bumped on commit.
///
/// Finer-grained reads keep the main thread free while the user works on big documents:
/// `viewSummary` changes only when the zoom level or rotation state changes (not on every pan frame),
/// `layerRows` holds one observable model per Layers-panel row (a commit re-renders only rows whose
/// content changed), and the pointer readout is fed outside SwiftUI (`pointerFeed`).
@Observable
@MainActor
public final class EditorSession: Identifiable, ToolContext {
    public let id = UUID()
    public var displayName: String
    public var fileURL: URL?
    /// The file at `fileURL` as this window last read or wrote it. Without one, Save can't tell whether it changed.
    @ObservationIgnored var fileRecord: FileRecord? {
        // Nobody compares with the contents of a file that was replaced.
        didSet {
            fileRevision += 1
            fileIsMissing = false
            if let fileRecord, fileRecord.contents != oldValue?.contents { oldValue?.contents?.cancel() }
        }
    }
    /// A save can replace the file at the same URL while Close is looking for it.
    @ObservationIgnored private(set) var fileRevision = 0
    @ObservationIgnored private(set) var fileIsMissing = false
    /// Imported pictures retain their source URL for window reuse, even when they need a new save destination.
    var requiresSaveAs = false
    /// Source-only data is absent from the document and cannot be recovered from a save snapshot.
    @ObservationIgnored var psdImportLosses: Set<PSDImportLoss> = []
    /// Unsaved changes since the last save/open (undoing back to the saved state clears it). Stored and
    /// written only when it flips, so the window's edited dot doesn't re-render on every commit.
    public private(set) var isDirty = false
    /// History entry that matches the file on disk.
    @ObservationIgnored private var savedHistoryEntryID: UUID? { didSet { historyDidChange() } }
    /// True while a save runs in the background.
    public internal(set) var isSaving = false
    /// What the person agreed to lose by saving this document as PSD. It lasts as long as the session.
    @ObservationIgnored var acceptedPSDLosses: Set<PSDSaveLoss> = []
    /// True while the document's print or page setup panel is open and while its pages are drawn.
    var isPrinting = false
    /// Paper, printer and scale from this document's last print or page setup. They last as long as the session.
    @ObservationIgnored var printInfo: NSPrintInfo?
    @ObservationIgnored var printOptions: PrintOptions?
    var inkSwatches: InkSwatches?
    private var inkOptions: ToolOptions?
    @ObservationIgnored var inkConversion: (() -> Void)?
    var isConvertingMode = false
    @ObservationIgnored var isTransferringImage = false
    /// The edit `isConvertingMode` stands for. Close and Quit wait for it, because it isn't in the history yet.
    @ObservationIgnored var runningEdit: RunningEdit?
    @ObservationIgnored private var savedPixelAspectRatio: PixelAspectRatio = .square

    // MARK: Document & history
    /// Every write through the live value, including in-place mutations and previews, invalidates
    /// background snapshots. This counter is independent of SwiftUI observation and undo.
    @ObservationIgnored public private(set) var documentRevision: UInt64 = 0
    @ObservationIgnored public var document: Document {
        didSet { documentRevision &+= 1 }
    }
    @ObservationIgnored public private(set) var committedDocument: Document
    /// Not observed: every commit changes it. Views read `historySummary` (menus) or `historyRevision`
    /// (the History panel's list) instead.
    @ObservationIgnored public private(set) var history: History { didSet { historyDidChange() } }
    /// Undo/redo titles and enabled states; written only when one of them changes (repeated brush
    /// strokes leave it alone, so the Edit menu doesn't rebuild on every stroke).
    public private(set) var historySummary = HistorySummary()
    /// Whether Undo and Redo are available: all the menu bar's SwiftUI commands read. The items' titles
    /// ("Undo Opacity") change with almost every edit and are set on the AppKit items (`UndoMenuTitles`),
    /// so title changes alone do not rebuild the menu bar.
    public private(set) var undoRedo = UndoRedoAvailability()
    /// Bumped whenever history entries or the current position change (the History panel).
    public private(set) var historyRevision = 0
    /// Named states kept beside the history (`EditorSession+Snapshots.swift`). Written only when a snapshot is added,
    /// renamed or deleted, so steps don't re-render their rows.
    public internal(set) var snapshots = HistorySnapshots()
    /// Bumped whenever the document's structure, properties, selection or history position change.
    public private(set) var structureRevision = 0
    /// Bumped whenever committed pixels change.
    public private(set) var pixelRevision = 0

    /// Observed read of the document for SwiftUI.
    public var snapshot: Document { _ = structureRevision; return document }

    // MARK: View
    static let viewExposureRange = -10.0...10.0
    /// Display gain in stops for this window or tab.
    private(set) var viewExposure = 0.0

    var exposureUnavailableReason: String? {
        menuFacts.pixelFormat == .rgba32f ? nil : "Exposure is available in 32-bit documents."
    }

    var resetExposureReason: String? {
        exposureUnavailableReason ?? (viewExposure == 0 ? "Exposure is already at zero." : nil)
    }

    func setViewExposure(_ stops: Double) {
        guard document.pixelFormat == .rgba32f else {
            showMessage("Exposure is available in 32-bit documents.")
            return
        }
        guard stops.isFinite else { return }
        let value = clamp(stops, Self.viewExposureRange.lowerBound, Self.viewExposureRange.upperBound)
        if viewExposure != value { viewExposure = value }
    }

    public var viewport = Viewport() {
        didSet { updateViewSummary() }
    }
    public internal(set) var canvasBackingScale = 1.0 {
        didSet { if canvasBackingScale != oldValue { updateViewSummary() } }
    }

    private func updateViewSummary() {
        let summary = ViewSummary(viewport, backingScale: canvasBackingScale)
        if summary != viewSummary { viewSummary = summary }
        let angle = viewport.rotationDegrees
        if angle != viewRotationDegrees { viewRotationDegrees = angle }
        let limits = ViewLimits(summary)
        if limits != viewLimits { viewLimits = limits }
    }
    /// What menus, the status bar and the options bar show about the view. Unlike `viewport`, it doesn't
    /// change while panning, so those views don't re-render on every scroll event.
    public private(set) var viewSummary = ViewSummary(Viewport())
    /// The angle readout for Rotate View. Separate from zoom and menu availability.
    public private(set) var viewRotationDegrees: Double = 0
    /// What the View menu and the options bar enable: changes only at the zoom limits or when rotation
    /// starts/ends, so zoom animations and pinches (a new `viewSummary.zoom` every frame) don't rebuild the menu bar.
    public private(set) var viewLimits = ViewLimits(ViewSummary(Viewport()))
    @ObservationIgnored public var viewSize: CGSize = CGSize(width: 1200, height: 800)
    /// Pointer position in document coordinates (Info panel), nil when outside. Published by the canvas at
    /// most ~30 times a second (`PointerPublisher`); the status bar reads `pointerFeed` at display rate.
    public var pointerLocation: CGPoint?
    /// Unthrottled pointer position for AppKit readouts (not observed).
    @ObservationIgnored public let pointerFeed = PointerFeed()
    /// Visibility reported by the canvas's AppKit window.
    var isWindowVisible = false

    // MARK: UI requests
    /// Boards (nil: the next new one) whose size menu was set to Custom. The options bar and Properties both show it.
    var customSizedArtboards: Set<LayerID?> = []
    private var presentedDialog: DialogRequest?
    /// Takes back what the dialog on screen changed live in the document. The dialog sets it with its first live edit, and
    /// `activeDialog` calls it once as that dialog goes away. It does nothing after the dialog's own OK or Cancel.
    @ObservationIgnored var revertDialogEdits: (() -> Void)?
    @ObservationIgnored private(set) var pickerInk: PaintInk?
    /// A new document's flat background, shown by the canvas until its first frame reaches the screen.
    @ObservationIgnored var openingFill: CGColor?
    public var activeDialog: DialogRequest? {
        get { presentedDialog }
        set {
            switch newValue {
            case .selectAndMask, .modifySelection:
                endPendingToolEdits()
                if let reason = availability.needsSelection { showMessage(reason); return }
            default: break
            }
            if newValue == .newGuide, let reason = newGuideUnavailableReason {
                showMessage(reason)
                return
            }
            if case .filter(let kind) = newValue {
                if let reason = filterReason(kind) { showMessage(reason); return }
            } else if case .adjustment(let kind) = newValue, paintTarget == .mask {
                if let reason = adjustmentReason(kind) { showMessage(reason); return }
            } else if let op = newValue?.inkOperation, !allows(op) { return }
            if newValue == .colorRange {
                // The dialog reads the picture, so an edit of it is finished by then. A selection being outlined changes none
                // of it and can go on after the dialog.
                let outlines = [ToolID.Group.marquee, .lasso, .wand].contains(activeToolID.group)
                endPendingToolEdits(sparing: outlines ? activeToolID : nil)
            }
            // A dialog reads the colors before the command it runs finishes them.
            if newValue != nil { finishColorSamples() }
            if case .colorPicker(let target) = newValue, paintTarget == .pixels, let format = document.inkFormat {
                pickerInk = paintInk(format: format, background: target == .background)
            } else { pickerInk = nil }
            if newValue?.id != presentedDialog?.id {
                // SwiftUI may not call `onDisappear` for the content of a closed sheet, and never before its closing animation ends.
                selectionPreview = nil
                endPreviewIfNeeded()
                let revert = revertDialogEdits
                revertDialogEdits = nil
                revert?()
            }
            presentedDialog = newValue
        }
    }
    public var statusMessage: String? {
        didSet { statusMessageDeadline = statusMessage == nil ? nil : .now.advanced(by: .seconds(4)) }
    }
    /// Hidden windows can let a message expire without scheduling an update.
    @ObservationIgnored private(set) var statusMessageDeadline: ContinuousClock.Instant?
    /// Bumped by `showMessage` so repeating the same message restarts its timer.
    public private(set) var statusMessageRevision = 0
    /// Shows foreground analysis progress in the status bar for either tool or menu entry.
    private(set) var foregroundAnalysisInProgress = false
    private(set) var contentAwareProgress: String?
    /// Layer currently edited inline by the Type tool.
    ///
    /// The Layers panel lists the edited layer from the moment editing starts, before its first commit (the Type
    /// tool inserts a new text layer uncommitted). Otherwise committing it on a press in the panel would insert
    /// a row and move every row below it under the pointer.
    public var textEditingLayerID: LayerID? {
        didSet {
            guard textEditingLayerID != oldValue else { return }
            layerRows.update(from: document, paintTarget: paintTarget)
            refreshMenuFacts()
        }
    }
    /// The active text layer's text and what its letters allow, so a commit elsewhere doesn't lay it out again.
    @ObservationIgnored var convertibleLetters: (text: TextContent, letters: TypeConversion.Letters)?
    /// One verified result for Flatten Image. Pixel edits, placement and canvas changes all change the key.
    @ObservationIgnored var flattenCoverage: (key: FlattenRaster, opaque: Bool)?
    /// What the menu bar shows about the document (see `MenuFacts`); written only when it changes.
    public private(set) var menuFacts = MenuFacts()
    private(set) var pathPaintAvailability: PathOps.PaintAvailability
    /// Pixel tools paint into the active layer's pixels or its mask. Falls back to pixels when the layer has no mask.
    /// Reset to `.pixels` whenever the active layer changes.
    private var selectedPaintTarget: PaintTarget = .pixels
    public var paintTarget: PaintTarget {
        get { selectedPaintTarget }
        set {
            guard newValue != selectedPaintTarget else { return }
            // Released paint belongs to the target it was made on: it lands there before the switch.
            endPendingToolEdits()
            selectedPaintTarget = newValue
            layerRows.update(from: document, paintTarget: newValue)
            refreshMenuFacts()
            refreshPathPaintAvailability()
        }
    }
    @ObservationIgnored private var paintTargetLayerID: LayerID?

    // MARK: Shell state
    /// The last non-empty selection, for Select ▸ Reselect.
    public internal(set) var lastSelection: Selection?
    /// The last filter applied, for Filter ▸ Last Filter (⌃⌘F).
    public internal(set) var lastFilter: Filter?
    /// View ▸ Rulers.
    public var showRulers: Bool {
        didSet { viewDefaults.set(showRulers, forKey: "chroma.showRulers") }
    }
    /// View ▸ Show Guides.
    public var showGuides = true {
        didSet {
            if showGuides, !showExtras { showExtras = true }
            onOverlayInvalidate?()
        }
    }
    /// View ▸ Extras: a window-local override for the canvas's display aids.
    public var showExtras = true
    /// View ▸ Lock Guides: guides stay visible and snap, but can't be moved or deleted one by one.
    public var guidesLocked = false
    /// View ▸ Grid (⌘'): the document grid (spacing and look in `CanvasPreferences.grid`). New windows start as the
    /// last one was left, like Rulers.
    public var showGrid: Bool {
        didSet {
            if showGrid, !showExtras { showExtras = true }
            if showGrid != oldValue { viewDefaults.set(showGrid, forKey: "chroma.showGrid") }
        }
    }
    /// View ▸ Pixel Grid (drawn by the renderer at high zoom).
    public var showPixelGrid: Bool {
        didSet { viewDefaults.set(showPixelGrid, forKey: "chroma.showPixelGrid") }
    }
    @ObservationIgnored private let viewDefaults: UserDefaults
    @ObservationIgnored let canvasPreferences: CanvasPreferences
    @ObservationIgnored let snapPreferences: SnapPreferences
    @ObservationIgnored let canvasMarkPreferences: CanvasMarkPreferences
    /// Tab hides every panel; Shift-Tab hides the right-hand dock only.
    public var panelsHidden = false
    public var dockHidden = false
    /// The canvas view hosting this session (weak), used for animated zooms and fit-to-window.
    @ObservationIgnored public weak var canvasHost: (any CanvasHosting)?
    /// Takes the canvas's clicks while a panel or dialog asks for a point in the image.
    @ObservationIgnored var canvasPicker: CanvasPicker?
    /// The selection an open dialog offers, for the canvas to show. It goes with the dialog.
    @ObservationIgnored var selectionPreview: SelectionPreview? {
        didSet { if selectionPreview !== oldValue { onSelectionPreview?() } }
    }
    @ObservationIgnored var onSelectionPreview: (() -> Void)?
    /// Called by `invalidateOverlay()` so the canvas can redraw its overlay without SwiftUI.
    @ObservationIgnored public var onOverlayInvalidate: (() -> Void)?

    // MARK: Tools
    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var usingInkTools = false
    @ObservationIgnored private var toolCache: [ToolID: any Tool] = [:]
    /// True while `endPendingToolEdits` runs, so a tool committing through the session can't re-enter it.
    @ObservationIgnored private var isEndingPendingToolEdits = false
    /// The header can have a live Opacity or Fill edit while the next command starts.
    @ObservationIgnored weak var editingLayerHeader: LayersHeaderController?
    /// Layers-panel row models, refreshed on every structural change (O(layers), diffed per row).
    @ObservationIgnored public let layerRows = LayerRowsModel()
    /// Paths-panel rows and summary (`PathRowsModel.swift`), refreshed with `layerRows`.
    @ObservationIgnored let pathRows = PathRowsModel()
    /// Bumped when the active tool's overlay should be redrawn.
    public private(set) var overlayRevision = 0
    /// Whether a Free Transform of layers or of a path is pending (the options bar's checkbox). Written only when it changes.
    public private(set) var isFreeTransforming = false
    public private(set) var freeTransformMode: TransformMode?
    /// Whether a transform of layers has been applied and its pixels are still being made. Written only when it changes.
    private(set) var isApplyingTransform = false
    /// The contours Path Selection has selected (its options bar). Written only when they change, so never during a drag.
    private(set) var selectedContours: Set<Int> = []
    /// What the transform commands do with the path under the active path tool. Nil when they take the layers. Written
    /// only when it changes.
    private(set) var pathTransform: PathTransformFacts?
    @ObservationIgnored var lastLayerTransform: TransformRepeat?
    @ObservationIgnored private var transformSelectionCoverage: (revision: UInt64, isHard: Bool)?

    /// Native ink permutation needs only the hard-edge fact, cached across commits with the same selection.
    func hardInkTransformSelection() -> Bool? {
        guard document.colorMode == .cmyk, let selection = document.selection else { return nil }
        if let coverage = transformSelectionCoverage, coverage.revision == selection.revision { return coverage.isHard }
        let hard = selection.isHardEdged
        transformSelectionCoverage = (selection.revision, hard)
        return hard
    }

    // MARK: Rendering hooks (set by the canvas view)
    @ObservationIgnored public internal(set) var transformPreview: TransformPreview?
    @ObservationIgnored var onTransformPreview: ((TransformPreview?) -> Void)?
    @ObservationIgnored private var canvasDraft: Document?
    @ObservationIgnored private(set) var canvasPaintTimestamp: Double?
    @ObservationIgnored private var patternRefinement: Task<Void, Never>?

    /// Only the canvas gets a draft during invalidation. History, tools, sampling and file
    /// commands always read the live document.
    var canvasDocument: Document { canvasDraft ?? document }

    public var supportsBrushPreview: Bool { onInvalidate != nil }

    public func invalidatePaint(_ rect: IntRect, timestamp: Double) {
        canvasPaintTimestamp = timestamp
        defer { canvasPaintTimestamp = nil }
        invalidate(rect)
    }

    public func previewBrush(_ raster: RasterContent, layer: LayerID, dirty: IntRect, timestamp: Double) {
        guard let onInvalidate else { return }
        var draft = document
        draft.updateLayer(layer) { $0.content = .pixels(raster) }
        canvasDraft = draft
        canvasPaintTimestamp = timestamp
        defer { canvasDraft = nil; canvasPaintTimestamp = nil }
        onInvalidate(dirty)
    }

    func redrawPattern(_ id: LayerID, live fill: PatternFill?, overlay: Bool) {
        patternRefinement?.cancel()
        patternRefinement = nil
        if let fill, let onInvalidate {
            let draft = fill.placementPreview(zoom: viewSummary.zoom)
            if draft != fill {
                var copy = document
                copy.updateLayer(id) {
                    if overlay { $0.style?.patternOverlay?.fill = draft }
                    else { $0.content = .patternFill(draft) }
                }
                canvasDraft = copy
                defer { canvasDraft = nil }
                // A pause or interrupted gesture must also restore the current, exact picture.
                patternRefinement = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    if !Task.isCancelled { self?.finishPatternPreview() }
                }
                onInvalidate(nil)
                return
            }
        }
        onInvalidate?(nil)
    }

    func finishPatternPreview() {
        guard let pending = patternRefinement else { return }
        pending.cancel()
        patternRefinement = nil
        onInvalidate?(nil)
    }

    @ObservationIgnored public var onInvalidate: ((IntRect?) -> Void)?
    @ObservationIgnored public let compositor = Compositor()
    @ObservationIgnored public let filterEngine = FilterEngine()
    @ObservationIgnored let compositeSampler = CompositeSampler()
    @ObservationIgnored var compositeCache: (revision: Int, image: PixelBuffer)?
    @ObservationIgnored private var compositePressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var compositeExpiry: DispatchSourceTimer?

    // MARK: Preview (dialogs)
    @ObservationIgnored private var previewBase: Document?
    @ObservationIgnored private var previewMaskLayer: LayerID?
    public var isPreviewing: Bool { previewBase != nil }
    /// Counts the previews begun, so a dialog can tell its own from the next one's.
    @ObservationIgnored private(set) var previewCount = 0

    public convenience init(document: Document, name: String, app: AppModel = .shared) {
        self.init(document: document, name: name, app: app, viewDefaults: nil)
    }

    init(document: Document, name: String, app: AppModel, viewDefaults: UserDefaults?) {
        let defaults = viewDefaults ?? .standard
        self.viewDefaults = defaults
        canvasPreferences = viewDefaults.map { CanvasPreferences(defaults: $0) } ?? .shared
        snapPreferences = viewDefaults.map { SnapPreferences(defaults: $0) } ?? .shared
        canvasMarkPreferences = viewDefaults.map { CanvasMarkPreferences(defaults: $0) } ?? .shared
        showRulers = defaults.object(forKey: "chroma.showRulers") as? Bool ?? false
        showGrid = defaults.object(forKey: "chroma.showGrid") as? Bool ?? false
        showPixelGrid = defaults.object(forKey: "chroma.showPixelGrid") as? Bool ?? true
        self.document = document
        self.committedDocument = document
        self.pathPaintAvailability = PathOps.PaintAvailability(in: document, target: .pixels)
        self.history = History(initial: document, name: "Open", limit: app.preferences.historyLimit)
        self.displayName = name
        self.app = app
        self.savedPixelAspectRatio = document.pixelAspectRatio
        self.viewport.pixelAspect = document.pixelAspectRatio.ratio
        self.savedHistoryEntryID = history.current.id
        historyDidChange()
        self.paintTargetLayerID = document.activeLayerID
        layerRows.update(from: document, paintTarget: paintTarget)
        pathRows.update(from: document)
        refreshMenuFacts()
        refreshPathTransform()
    }

    /// Keeps at most `limit` history entries. Not an edit: the document, its saved state and pending tool work stay.
    func setHistoryLimit(_ limit: Int) {
        if history.limit != limit { history.limit = limit }
    }

    private func historyDidChange() {
        historyRevision += 1
        let summary = HistorySummary(history)
        if summary != historySummary { historySummary = summary }
        let flags = UndoRedoAvailability(canUndo: summary.canUndo, canRedo: summary.canRedo)
        if flags != undoRedo { undoRedo = flags }
        refreshSavedState()
    }

    func refreshSavedState() {
        let dirty = history.current.id != savedHistoryEntryID || document.pixelAspectRatio != savedPixelAspectRatio
        if dirty != isDirty { isDirty = dirty }
    }

    private func refreshMenuFacts() {
        if document.colorMode == .cmyk || inkSwatches != nil { refreshInkSwatches() }
        let facts = MenuFacts(self)
        if facts != menuFacts { menuFacts = facts }
    }

    private func refreshPathPaintAvailability() {
        let facts = PathOps.PaintAvailability(in: document, target: paintTarget)
        if facts != pathPaintAvailability { pathPaintAvailability = facts }
    }

    // MARK: ToolContext

    public var foregroundColor: RGBA {
        get { document.constrainInterfaceColor(app.foregroundColor) }
        set { app.foregroundColor = document.previewInterfaceColor(document.constrainColor(newValue)) }
    }
    public var backgroundColor: RGBA {
        get { document.constrainInterfaceColor(app.backgroundColor) }
        set { app.backgroundColor = document.previewInterfaceColor(document.constrainColor(newValue)) }
    }
    public var options: ToolOptions {
        get {
            guard menuFacts.colorMode == .cmyk else { return app.toolOptions }
            if let inkOptions { return inkOptions }
            var initial = app.toolOptions
            initial.paint.fillTolerance = 0
            initial.paint.fillAntiAlias = false
            initial.paint.fillSampleAllLayers = false
            initial.paint.fillBlendMode = .normal
            initial.paint.brush.blendMode = .normal
            initial.paint.pencil.blendMode = .normal
            initial.paint.eraser.blendMode = .normal
            initial.paint.brush.airbrush = false
            initial.paint.pencil.airbrush = false
            initial.paint.eraser.airbrush = false
            initial.selection.cropOutput = CropOutput()
            initial.selection.showTransformControls = false
            initial.selection.autoSelectLayer = false
            initial.vector.penOutput = .path
            return initial
        }
        set {
            if document.colorMode == .cmyk { inkOptions = newValue } else { app.toolOptions = newValue }
        }
    }

    /// The session resolves outstanding paint before undo, history jumps and every command
    /// (`endPendingToolEdits`), so a brush may finish its stroke after mouse-up without blocking.
    public var supportsDeferredBrushCommit: Bool { true }

    public func commit(_ actionName: String) {
        commit(actionName, constrainingEdits: true)
    }

    public func commitTransform(_ actionName: String, repeating transform: TransformRepeat, exact: Bool) {
        let previous = history.current.id
        commit(actionName, constrainingEdits: !exact)
        guard history.current.id != previous else { return }
        lastLayerTransform = transform
        refreshMenuFacts()
    }

    public func commit(_ actionName: String, painting paint: UsedPaint) {
        recordingPaint(paint) { commit(actionName) }
    }

    private func commit(_ actionName: String, constrainingEdits: Bool) {
        let signpost = PerfSignpost.commit.beginInterval("commit", id: PerfSignpost.commit.makeSignpostID(), "\(actionName, privacy: .public)")
        defer { PerfSignpost.commit.endInterval("commit", signpost) }
        if document.colorMode == .cmyk {
            do { try document.validateInkStack() }
            catch { revert(); showMessage(error.localizedDescription); return }
        }
        if document.selection == nil, let previous = committedDocument.selection, !previous.isEmpty { lastSelection = previous }
        let constrained = constrainingEdits && document.constrainEdits(since: committedDocument)
        history.record(actionName, document)
        committedDocument = document
        structureDidChange()
        pixelRevision += 1
        compositeCache = nil
        if constrained { onInvalidate?(nil) }
    }

    public func takeBackStep(adding layer: LayerID) -> Bool {
        guard history.canUndo, history.current.document.layer(layer) != nil,
              history.entries[history.currentIndex - 1].document.layer(layer) == nil,
              let previous = history.undo() else { return false }
        restore(previous)
        return true
    }

    public func revert() {
        document = committedDocument
        compositeCache = nil
        onInvalidate?(nil)
        invalidateOverlay()
    }

    public func invalidate(_ documentRect: IntRect?) {
        compositeCache = nil
        onInvalidate?(documentRect)
    }
    public func invalidateOverlay() {
        overlayRevision += 1
        refreshFreeTransformState()
        refreshSelectedContours()
        refreshPathTransform()
        onOverlayInvalidate?()
    }

    public func invalidateBrushOutline(for tool: ToolID) {
        if (canvasHost as? CanvasNSView)?.updateBrushOutline(for: tool) != true { invalidateOverlay() }
    }

    func refreshPathTransform() {
        // A tool made for the other kind of document is about to be replaced.
        let tool = usingInkTools == (document.colorMode == .cmyk) ? toolCache[app.activeToolID] : nil
        // A gesture changes the path once, on release.
        guard tool?.hasPendingState != true || isFreeTransforming else { return }
        let facts = PathTools.transformFacts(for: app.activeToolID, tool: tool, in: self)
        if facts != pathTransform { pathTransform = facts }
    }

    private func refreshSelectedContours() {
        // A tool made for the other kind of document is about to be replaced.
        let tool = usingInkTools == (document.colorMode == .cmyk) ? toolCache[.pathSelection] : nil
        guard tool?.hasPendingState != true else { return }
        let contours = tool.map { PathTools.selectedContours(with: $0, in: self) } ?? []
        if contours != selectedContours { selectedContours = contours }
    }

    func refreshFreeTransformState() {
        let mode = SelectionTools.freeTransformMode(self)
        if mode != freeTransformMode { freeTransformMode = mode }
        if (mode != nil) != isFreeTransforming { isFreeTransforming = mode != nil }
        let applying = SelectionTools.isApplyingTransform(in: self)
        if applying != isApplyingTransform { isApplyingTransform = applying }
    }

    public func finishReleasedPaint() {
        for (id, tool) in toolCache where id != .eyedropper && tool.hasPendingState {
            tool.resolvePendingPaint(self, includeInProgress: false)
        }
    }

    public func compositeImage() -> PixelBuffer {
        finishReleasedPaint()
        let revision = structureRevision
        if compositeCache?.revision != revision {
            let image = compositor.flatten(document)
            guard !image.size.isEmpty else { return image }
            compositeCache = (revision, image)
        }
        if compositeExpiry == nil { createCompositeCacheSources() }
        compositeExpiry?.schedule(deadline: .now() + .milliseconds(500))
        return compositeCache?.image ?? PixelBuffer(size: .zero)
    }

    public func sampleCompositeColor(_ snapshot: Document, in region: IntRect) throws -> RGBA? {
        try compositor.meanCompositeColor(snapshot, in: region)
    }

    /// The Eyedropper samples in the background and the colors belong to the app. Call this before a press, command,
    /// dialog, panel button or key uses, stores or replaces them. A sample can come from another document.
    func finishColorSamples() {
        for other in app.sessions where other !== self { PaintTools.finishColorSamples(in: other) }
        PaintTools.finishColorSamples(in: self)
    }

    /// Call this as well before code reads the foreground ink itself. A canvas press, X and the color picker take a pending
    /// sample along as a `PaintInk` instead, so they don't wait for it. D replaces both inks. Fill and Canvas Size finish
    /// their samples with the other pending work when OK applies them.
    func finishForegroundInkSample() { PaintTools.finishForegroundInkSample(in: self) }

    public func swatchRevision(background: Bool) -> Int { background ? app.backgroundRevision : app.foregroundRevision }
    public func storedSwatch(background: Bool) -> RGBA { background ? app.backgroundColor : app.foregroundColor }
    public func restoreSwatch(_ color: RGBA, background: Bool) {
        if background { app.backgroundColor = color } else { app.foregroundColor = color }
    }

    private func createCompositeCacheSources() {
        let expire: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.compositeCache = nil }
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler(handler: expire)
        pressure.resume()
        compositePressure = pressure

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: expire)
        timer.resume()
        compositeExpiry = timer
    }

    public func beginTextEditing(layerID: LayerID) {
        if let reason = ToolID.text.unavailableReason(mode: document.colorMode, depth: document.bitDepth) {
            showMessage(reason)
            return
        }
        textEditingLayerID = layerID
    }
    public func showMessage(_ text: String) {
        statusMessage = text
        statusMessageRevision += 1
    }
    public func setForegroundAnalysisInProgress(_ inProgress: Bool) {
        foregroundAnalysisInProgress = inProgress
    }
    public func setContentAwareProgress(_ action: String?) {
        contentAwareProgress = action
    }
    public func selectTool(_ id: ToolID) { setActiveTool(id) }

    // MARK: Tool management

    public var activeToolID: ToolID { app.activeToolID }
    public var activeTool: any Tool { tool(for: app.activeToolID) }

    func observedToolUnavailableReason(_ id: ToolID) -> String? {
        id.unavailableReason(mode: menuFacts.colorMode, depth: menuFacts.bitDepth,
                             exact16Reason: menuFacts.exact16Reason)
    }

    func toolUnavailableReason(_ id: ToolID) -> String? {
        id.unavailableReason(mode: document.colorMode, depth: document.bitDepth,
                             exact16Reason: document.exact16BitEditingUnavailableReason)
    }

    public func pendingTool(for id: ToolID) -> (any Tool)? {
        guard let tool = toolCache[id], tool.hasPendingState else { return nil }
        return tool
    }

    public func tool(for id: ToolID) -> any Tool {
        let inks = document.colorMode == .cmyk
        if inks != usingInkTools {
            toolCache.removeAll()
            usingInkTools = inks
        }
        if let t = toolCache[id] { return t }
        let t = inks ? ToolFactory.makeCMYK(id) : ToolFactory.make(id)
        toolCache[id] = t
        return t
    }

    public func setActiveTool(_ id: ToolID) {
        if let reason = toolUnavailableReason(id) { showMessage(reason); return }
        guard id != app.activeToolID else { return }
        SelectionTools.cancelObjectAnalysis(in: self)
        let previous = tool(for: app.activeToolID)
        for other in app.sessions where other !== self { other.endPendingToolEdits() }
        if contentAwareProgress != nil, let fill = pendingTool(for: .remove), previous !== fill {
            fill.resolvePendingBeforeCommand(removing: [], self)
        }
        previous.deactivate(self)
        app.activeToolID = id
        app.lastToolInGroup[id.group] = id
        tool(for: id).activate(self)
        invalidateOverlay()
    }

    /// Single-key tool shortcuts: the slot whose key is `ch`. Shift (`cycle`) steps through the slot's tools,
    /// skipping ones this document can't use. Returns false when no slot uses the key.
    @discardableResult
    public func selectTool(forShortcut ch: Character, cycle: Bool) -> Bool {
        guard let group = ToolID.Group.allCases.first(where: { $0.shortcut == ch }) else { return false }
        let candidates = group.tools.filter { toolUnavailableReason($0) == nil }
        guard !candidates.isEmpty else {
            // No tool in the slot works here: the refusal says why rather than ignoring the key.
            setActiveTool(group.tools[0])
            return true
        }
        let current = activeToolID
        let next: ToolID
        if cycle, let i = candidates.firstIndex(of: current) {
            next = candidates[(i + 1) % candidates.count]
        } else if candidates.contains(current) {
            next = current
        } else {
            next = candidates.first { app.lastToolInGroup[group] == $0 } ?? candidates[0]
        }
        setActiveTool(next)
        return true
    }

    // MARK: Pending tool edits

    /// The same commit boundary serves every pixel format. By the time the reader or command
    /// takes its snapshot, all submitted brush samples have reached the live document.
    func afterPendingToolEdits(removing layers: Set<LayerID> = [], _ action: () -> Void) {
        endPendingToolEdits(removing: layers)
        action()
    }

    func waitForPendingToolEdits() async { endPendingToolEdits() }

    public func endPendingToolEdits(removing layers: Set<LayerID> = [], sparing spared: ToolID? = nil) {
        guard !isEndingPendingToolEdits else { return }
        isEndingPendingToolEdits = true
        defer { isEndingPendingToolEdits = false }
        editingLayerHeader?.finishEdit()
        finishColorSamples()
        var removed = layers
        func includeChildren(of layer: Layer) {
            for child in layer.children ?? [] where removed.insert(child.id).inserted { includeChildren(of: child) }
        }
        for id in layers {
            if let layer = document.layer(id) { includeChildren(of: layer) }
        }
        for (id, tool) in toolCache where id != spared {
            tool.resolvePendingPaint(self, includeInProgress: true)
            if tool.hasPendingState { tool.resolvePendingBeforeCommand(removing: removed, self) }
        }
        discardUnfinishedLayers(sparing: spared)
    }

    /// Removes layers a tool began drawing and left with nothing to show. Undo can bring one back while another tool is
    /// active, so the canvas also asks before a press.
    func discardUnfinishedLayers(sparing spared: ToolID? = nil) {
        for (id, tool) in toolCache where id != spared { tool.discardUnfinishedLayer(self) }
    }

    /// Before undo, redo and history jumps: paint that finished on mouse-up commits (so the same undo
    /// reverts it), and so do color matches (`SelectionTools.finishMatchesForHistory`); anything else pending belongs to
    /// the current history state and is cancelled.
    /// Returns true when the active tool had a live edit, which undo consumes.
    @discardableResult
    private func cancelPendingToolEditsForHistory(undoing: Bool = false) -> Bool {
        guard !isEndingPendingToolEdits else { return false }
        isEndingPendingToolEdits = true
        defer { isEndingPendingToolEdits = false }
        editingLayerHeader?.finishEdit()
        for tool in toolCache.values { tool.resolvePendingPaint(self, includeInProgress: false) }
        SelectionTools.finishMatchesForHistory(in: self, undoing: undoing)
        // Select ▸ Subject runs Object Selection's analysis while another tool is active; undo consumes it too.
        let cancelledAnalysis = SelectionTools.cancelObjectAnalysis(in: self)
        let cancelledMatch = SelectionTools.cancelMatch(in: self)
        let cancelledFill = ContentAwareTools.cancelFill(in: self)
        if isTransferringImage { cancelInkConversion() }
        var cancelledActive = cancelledAnalysis || cancelledMatch || cancelledFill || isTransferringImage
        for (id, tool) in toolCache where tool.hasPendingState {
            tool.cancelPending(self)
            if id == app.activeToolID { cancelledActive = true }
        }
        return cancelledActive
    }

    // MARK: Generic edits

    /// Applies one undoable edit after outstanding paint.
    public func perform(_ name: String, _ body: @escaping (inout Document) throws -> Void) rethrows {
        try performImmediately(name, body)
    }

    func performImmediately(_ name: String, constrainingEdits: Bool = true,
                            _ body: (inout Document) throws -> Void) rethrows {
        let signpost = PerfSignpost.commit.beginInterval("perform", id: PerfSignpost.commit.makeSignpostID(), "\(name, privacy: .public)")
        defer { PerfSignpost.commit.endInterval("perform", signpost) }
        endPreviewIfNeeded()
        endPendingToolEdits()
        try body(&document)
        commit(name, constrainingEdits: constrainingEdits)
        onInvalidate?(nil)
    }

    /// Changes that shouldn't create a history step (e.g. selecting a layer, expanding a group).
    /// Ends pending tool edits first, so tools call it only when they hold none (Move's auto-select).
    public func modifyWithoutHistory(_ body: @escaping (inout Document) -> Void) {
        modifyImmediatelyWithoutHistory(body)
    }

    /// Layer focus belongs to the window. Copy only that metadata to the committed snapshot
    /// so changing rows never commits a partial stroke.
    func changeLayerFocus(_ body: @escaping (inout Document) -> Void) {
        guard document.inkFormat != nil else { modifyWithoutHistory(body); return }
        endPendingToolEdits()
        body(&document)
        committedDocument.activeLayerID = document.activeLayerID
        committedDocument.selectedLayerIDs = document.selectedLayerIDs
        structureDidChange(pixels: false)
    }

    /// These tools finish released edits when deactivated, so only the active one can be waiting.
    var releasedSelectionTool: (any QueuedSelectionTool)? {
        guard let tool = toolCache[activeToolID] as? any QueuedSelectionTool, tool.hasReleasedSelection else { return nil }
        return tool
    }

    func setGroupDisclosure(_ id: LayerID, expanded: Bool) {
        pendingTool(for: .artboard)?.cancelPending(self)
        // Settle submitted paint before changing the structure revision. Leave live crop frames alone.
        for tool in toolCache.values where tool.hasPendingState {
            PaintTools.finishSubmittedPaint(tool, in: self)
        }
        SelectionTools.finishMatches(in: self)
        // Disclosure changes the structure revision that queued selections check before publishing.
        releasedSelectionTool?.resolvePendingBeforeCommand(removing: [], self)
        SelectionTools.finishSubmittedCrop(in: self)
        func update(_ doc: inout Document) {
            doc.updateLayer(id) { layer in
                if case .group(var group) = layer.content { group.isExpanded = expanded; layer.content = .group(group) }
            }
        }
        let previous = documentRevision
        let previousStructure = structureRevision
        update(&document)
        update(&committedDocument)
        PaintTools.groupDisclosureDidChange(from: previous, in: self)
        structureDidChange(pixels: false)
        SelectionTools.groupDisclosureDidChange(from: previousStructure, in: self, update: update)
    }

    fileprivate func modifyImmediatelyWithoutHistory(_ body: (inout Document) -> Void) {
        endPendingToolEdits()
        body(&document)
        committedDocument = document
        structureDidChange(pixels: false)
    }

    public func setSampledInk(_ ink: CMYKSample, background: Bool) {
        if background {
            document.backgroundInk = ink
            committedDocument.backgroundInk = ink
        } else {
            document.foregroundInk = ink
            committedDocument.foregroundInk = ink
        }
        refreshInkSwatches()
    }

    /// Bumps revisions after a structural change and keeps `paintTarget` valid for the active layer.
    private func structureDidChange(pixels: Bool = true) {
        structureRevision += 1
        // A resize, crop or history jump can leave the remembered mask on a different canvas.
        if let lastSelection, lastSelection.size != document.size { self.lastSelection = nil }
        defer {
            layerRows.update(from: document, paintTarget: paintTarget)
            pathRows.update(from: document)
            refreshMenuFacts()
            refreshPathPaintAvailability()
            refreshSelectedContours()
            refreshPathTransform()
        }
        if pixels {
            pixelRevision += 1
            compositeCache = nil
        }
        let active = document.activeLayerID
        if active != paintTargetLayerID {
            paintTargetLayerID = active
            selectedPaintTarget = .pixels
        } else if paintTarget == .mask, document.activeLayer?.mask == nil {
            selectedPaintTarget = .pixels
        }
    }

    // MARK: History

    public func undo() {
        endPreviewIfNeeded()
        if cancelPendingToolEditsForHistory(undoing: true) { return }
        guard let d = history.undo() else { return }
        restore(d)
    }
    public func redo() {
        endPreviewIfNeeded()
        cancelPendingToolEditsForHistory()
        guard let d = history.redo() else { return }
        restore(d)
    }
    public func jumpToHistory(_ index: Int) {
        // Settling can commit a released stroke, which drops undone steps or the oldest one and shifts the rest.
        guard let chosen = history.entries[safe: index]?.id else { return }
        settleForHistory()
        guard let index = history.entries.firstIndex(where: { $0.id == chosen }) else { return }
        restore(history.jump(to: index))
    }
    /// What comes before a history state is read or replaced: released paint commits, and a dialog preview and
    /// everything else unfinished is cancelled.
    func settleForHistory() {
        endPreviewIfNeeded()
        cancelPendingToolEditsForHistory()
    }
    /// Shows a state recorded earlier as a new step, so Undo returns to the state it replaces. Call
    /// `settleForHistory()` first.
    func recordRestoring(_ d: Document, stateID: UUID, name: String) {
        history.record(name, keepingSessionChoices(in: d), stateID: stateID)
        restore(history.current.document)
    }
    private func restore(_ d: Document) {
        let signpost = PerfSignpost.commit.beginInterval("restore", id: PerfSignpost.commit.makeSignpostID())
        defer { PerfSignpost.commit.endInterval("restore", signpost) }
        let restored = keepingSessionChoices(in: d)
        document = restored
        committedDocument = restored
        structureDidChange()
        onInvalidate?(nil)
        invalidateOverlay()
    }
    /// A recorded state as this window shows it: the pixel aspect ratio, the paint inks and the selected vector mask are
    /// the current ones.
    func keepingSessionChoices(in d: Document) -> Document {
        var restored = d
        restored.pixelAspectRatio = document.pixelAspectRatio
        restored.keepVectorMaskShown(from: document)
        if restored.colorMode == .cmyk, document.colorMode == .cmyk, restored.inkFormat == document.inkFormat,
           restored.cmykProfile?.digest == document.cmykProfile?.digest {
            restored.foregroundInk = document.foregroundInk
            restored.backgroundInk = document.backgroundInk
        }
        return restored
    }

    // MARK: Live preview for dialogs

    /// Starts a preview: subsequent `updatePreview` calls re-derive the document from the state at this moment.
    public func beginPreview() {
        guard previewBase == nil else { return }
        endPendingToolEdits()
        previewBase = committedDocument
        previewCount += 1
    }
    func beginMaskPreview(for id: LayerID) {
        beginPreview()
        previewMaskLayer = id
    }

    /// Replaces the displayed document with `body` applied to the preview base.
    public func updatePreview(_ body: (inout Document) throws -> Void) rethrows {
        guard let base = previewBase else { return }
        var d = base
        try body(&d)
        document = d
        if let id = previewMaskLayer { layerRows.updateMaskThumbnail(in: document, for: id) }
        invalidate(nil)
    }
    /// Ends the preview, committing under `name` or discarding when nil.
    public func endPreview(commit name: String?) {
        guard previewBase != nil else { return }
        previewBase = nil
        let maskLayer = previewMaskLayer
        previewMaskLayer = nil
        if let name { commit(name) } else { revert() }
        if let id = maskLayer { layerRows.updateMaskThumbnail(in: document, for: id) }
        onInvalidate?(nil)
    }
    func endPreviewIfNeeded() { if previewBase != nil { endPreview(commit: nil) } }

    // MARK: Saving

    /// Another window saved over this one's file. The document here is in no file anymore, so it is unsaved and Save
    /// asks for a new place.
    func loseFile() {
        guard let lost = fileURL else { return }
        fileURL = nil
        fileRecord = nil
        psdImportLosses.removeAll()
        markNeverSaved()
        showMessage("Another window saved over “\(lost.lastPathComponent)”. Save this version under a new name to keep it.")
    }

    /// Names the file this window shows, and what this window knows about it.
    func setFile(_ url: URL, record: FileRecord?) {
        fileURL = url
        fileRecord = record
        displayName = url.deletingPathExtension().lastPathComponent
    }

    public func markSaved(to url: URL) {
        markSaved(to: url, record: nil, at: history.current.id, pixelAspectRatio: document.pixelAspectRatio)
    }

    /// Records that the current history state matches the file on disk (clears `isDirty`).
    public func markSavedAtCurrentState() {
        setSavedEntry(history.current.id, pixelAspectRatio: document.pixelAspectRatio)
    }
    /// Which edit the document stands at. Two equal values mean that nothing changed in between.
    struct EditState: Equatable {
        fileprivate let entry: UUID
        fileprivate let pixelAspectRatio: PixelAspectRatio
    }
    var editState: EditState { EditState(entry: history.current.id, pixelAspectRatio: document.pixelAspectRatio) }

    /// Marks a document that exists in no file, so closing it asks to save even before its first edit.
    func markNeverSaved() { savedHistoryEntryID = nil }
    /// Keep the original destination and its replacement checks if the person chooses Save.
    func markFileMissing() {
        fileIsMissing = true
        markNeverSaved()
    }
    /// Marks a specific history entry as the saved state (saves that started before later edits).
    func setSavedEntry(_ id: UUID, pixelAspectRatio: PixelAspectRatio) {
        fileIsMissing = false
        savedPixelAspectRatio = pixelAspectRatio
        savedHistoryEntryID = id
    }
}

/// ToolContext's nonescaping edit is made inside an already ordered gesture (e.g. Move auto-select).
/// Session commands use the escaping overload so their mutation can follow outstanding paint.
public extension ToolContext where Self == EditorSession {
    func modifyWithoutHistory(_ body: (inout Document) -> Void) {
        (self as EditorSession).modifyImmediatelyWithoutHistory(body)
    }
}

/// The zoom-independent part of `ViewSummary` (menu and button enablement).
public struct ViewLimits: Equatable, Sendable {
    public var isRotated: Bool
    public var canZoomIn: Bool
    public var canZoomOut: Bool

    public init(_ s: ViewSummary) {
        isRotated = s.isRotated
        canZoomIn = s.canZoomIn
        canZoomOut = s.canZoomOut
    }
}

public struct UndoRedoAvailability: Equatable, Sendable {
    public var canUndo = false
    public var canRedo = false
}

/// What the Edit menu shows about undo history.
public struct HistorySummary: Equatable, Sendable {
    public var undoName: String?
    public var redoName: String?
    public var canUndo = false
    public var canRedo = false

    public init() {}
    public init(_ h: History) {
        undoName = h.undoName
        redoName = h.redoName
        canUndo = h.canUndo
        canRedo = h.canRedo
    }
}

/// The parts of the view state that menus and bars display. Equal for every pan position, so writing it
/// only when it differs keeps panning from invalidating those views.
public struct ViewSummary: Equatable, Sendable {
    public var zoom: Double
    public var isRotated: Bool
    public var canZoomIn: Bool
    public var canZoomOut: Bool

    public init(_ v: Viewport, backingScale: Double = 1) {
        zoom = v.zoom * backingScale
        isRotated = v.normalizedRotation != 0
        canZoomIn = v.zoom < Viewport.maxZoom - 1e-6
        canZoomOut = v.zoom > Viewport.minZoom + 1e-6
    }
}
