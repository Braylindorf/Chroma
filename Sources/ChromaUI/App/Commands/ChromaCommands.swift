// The menu bar: File, Edit, Image, Layer, Select, Filter, View, Window, Help. Items act
// on the focused document window's session; items that can't apply are disabled (the reason strings live in
// `EditorSession.Availability` and show as help tags elsewhere).
import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
import SwiftUI

/// Everything the menus' titles and enabled states depend on, read from observed state. `MenuRefresher`
/// watches it: SwiftUI rebuilds command menus only when they open, so without a refresh a shortcut could
/// act on stale enabled state (e.g. ⌘Z still disabled right after the first edit).
struct MenuState: Equatable {
    var session: UUID?
    var structure = 0
    var historyIndex = 0
    var historyCount = 0
    var hasDialog = false
    var isSaving = false
    var isConverting = false
    var isPrinting = false
    var lastFilter: FilterKind?
    var paintTarget = PaintTarget.pixels
    var hasLastSelection = false
    var newPatternFillReason: String?
    var patternOverlayReason: String?
    var canZoomIn = false
    var canZoomOut = false
    var rotated = false
    var rulers = false
    var guides = false
    var extras = false
    var guidesLocked = false
    var grid = false
    var rulerUnit = LengthUnit.pixels
    var pixelGrid = false
    var panelsHidden = false
    var hiddenPanels: Set<String> = []
    var recents: [URL] = []
    var sessionCount = 0
    var snap = SnapSettings()
    var showsSlices = true
    var showsColorSamplers = true
    var showsArtboardOutlines = true
    var performanceHUD = false
    /// Type menu: whether the target text layer is paragraph text (nil: no text layer).
    var paragraphText: Bool?
    var isEditingText = false
    var textActions = TextActions()
    var hasEditToCancel = false
    var pendingSelectionMatch: UUID?
    var pathTransform: PathTransformFacts?
    var documentWindow = MenuWindowState.DocumentWindow()

    @MainActor init(_ app: AppModel) {
        sessionCount = app.sessions.count
        recents = RecentDocuments.shared.urls
        hiddenPanels = WorkspaceLayout.shared.hiddenPanels
        snap = SnapPreferences.shared.settings
        let marks = CanvasMarkPreferences.shared
        showsSlices = marks.showsSlices
        showsColorSamplers = marks.showsColorSamplers
        showsArtboardOutlines = marks.showsArtboardOutlines
        performanceHUD = PerformanceHUDSettings.shared.isVisible
        rulerUnit = CanvasPreferences.shared.rulerUnit
        isEditingText = MenuWindowState.shared.isEditingText
        textActions = MenuWindowState.shared.textActions
        hasEditToCancel = MenuWindowState.shared.hasEditToCancel
        pendingSelectionMatch = MenuWindowState.shared.pendingSelectionMatch
        documentWindow = MenuWindowState.shared.documentWindow
        guard let s = app.activeSession else { return }
        session = s.id
        structure = s.structureRevision
        historyIndex = s.history.currentIndex
        historyCount = s.history.entries.count
        hasDialog = s.activeDialog != nil
        isSaving = s.isSaving
        isConverting = s.isConvertingMode
        isPrinting = s.isPrinting
        lastFilter = s.lastFilter?.kind
        paintTarget = s.paintTarget
        pathTransform = s.pathTransform
        hasLastSelection = s.lastSelection != nil
        newPatternFillReason = s.newPatternFillReason
        patternOverlayReason = s.activePatternOverlayReason
        canZoomIn = s.viewSummary.canZoomIn
        canZoomOut = s.viewSummary.canZoomOut
        rotated = s.viewSummary.isRotated
        rulers = s.showRulers
        guides = s.showGuides
        extras = s.showExtras
        guidesLocked = s.guidesLocked
        grid = s.showGrid
        pixelGrid = s.showPixelGrid
        panelsHidden = s.panelsHidden
        paragraphText = s.menuFacts.paragraphText
    }
}

struct ChromaCommands: Commands {
    let app: AppModel

    var body: some Commands {
        FileCommands(app: app)
        EditCommands(app: app)
        ImageCommands()
        LayerCommands()
        TypeCommands()
        SelectCommands()
        FilterCommands()
        ViewCommands()
        WindowCommands(app: app)
        HelpCommands(app: app)
        CommandGroup(replacing: .appVisibility) {
            Button("Hide Chroma") { NSApp.hide(nil) }
                .keyboardShortcut("h", modifiers: [.command, .control])
            Button("Hide Others") { NSApp.hideOtherApplications(nil) }
                .keyboardShortcut("h", modifiers: [.command, .option])
            Button("Show All") { NSApp.unhideAllApplications(nil) }
        }
    }
}

/// Function keys for menu shortcuts (⇧F5 Fill, ⇧F6 Feather).
enum FunctionKey {
    static func key(_ code: Int) -> KeyEquivalent {
        KeyEquivalent(Character(UnicodeScalar(code) ?? " "))
    }
    static let f5 = key(NSF5FunctionKey)
    static let f6 = key(NSF6FunctionKey)
}

/// The session the menus act on: the main window's document, unless a dialog is up on it.
/// (Tracked by the shell rather than `@FocusedValue`, which can lag behind AppKit's main window when the
/// focused view is AppKit's canvas.)
@MainActor
func commandTarget(_ session: EditorSession?) -> EditorSession? {
    guard let s = session, s.activeDialog == nil, AppModel.shared.sessions.contains(where: { $0 === s }) else { return nil }
    return s
}

// MARK: - File

struct FileCommands: Commands {
    let app: AppModel
    private var recents: RecentDocuments { .shared }

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        CommandGroup(replacing: .newItem) {
            Button("New…") { app.presentNewDocument(from: s) }
                .keyboardShortcut("n")
            Button("Open…") { DocumentActions.showOpenPanel(app) }
                .keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(recents.urls, id: \.self) { url in
                    Button(url.lastPathComponent) { DocumentActions.open(url, app: app) }
                }
                Divider()
                Button("Clear Menu") { recents.clear() }.disabled(recents.urls.isEmpty)
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
            Button("Close All") { DocumentActions.closeAll() }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(app.sessions.isEmpty)
            Divider()
            DocumentItems(session: s) {
                Button("Save") { if let s { DocumentActions.save(s) } }
                    .keyboardShortcut("s")
                    .disabled(s?.isSaving == true)
                Button("Save As…") { if let s { DocumentActions.saveAs(s) } }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(s?.isSaving == true)
            }
        }
        CommandGroup(replacing: .importExport) {
            Menu("Export") {
                DocumentItems(session: s) {
                    Button("Quick Export as PNG…") { if let s { DocumentActions.quickExportPNG(s) } }
                        .keyboardShortcut("'", modifiers: [.command, .option, .shift])
                        .disabledMenuItem(because: s == nil ? "Open a document to export." :
                            s?.quickPNGReason)
                    if ExportFormat.avif.hasPlatformEncoder {
                        Button("Quick Export as AVIF…") { if let s { DocumentActions.quickExport(s, format: .avif) } }
                            .disabledMenuItem(because: s == nil ? "Open a document to export." :
                                s.flatMap { ExportFormat.avif.unavailableReason(in: $0.menuFacts.colorMode) })
                    }
                    Button("Export As…") { s?.activeDialog = .export }
                        .keyboardShortcut("w", modifiers: [.command, .option, .shift])
                    Button("Artboards to Files…") { if let s { SliceExport.run(s, batch: .artboards) } }
                        .disabledMenuItem(because: s?.menuFacts.artboardExportReason ?? (s == nil ? "Open a document to export." : nil))
                    ExportSlicesItem(session: s)
                }
            }
        }
        CommandGroup(replacing: .printItem) {
            let reason = s == nil ? "Open a document to print." : s?.printReason
            DocumentItems(session: s) {
                Button("Page Setup…") { if let s { DocumentPrinting.pageSetup(s) } }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabledMenuItem(because: reason)
                Button("Print…") { if let s { DocumentPrinting.print(s) } }
                    .keyboardShortcut("p")
                    .disabledMenuItem(because: reason)
            }
        }
    }
}

// MARK: - Edit

struct EditCommands: Commands {
    let app: AppModel

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        // Titles: `UndoMenuTitles` names the action on the AppKit items ("Undo Opacity") without a rebuild.
        let h = s?.undoRedo
        let window = MenuWindowState.shared
        let text = window.isEditingText ? window.textActions : nil
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                if !TextResponder.send(Selector(("undo:"))) { s?.undo() }
            }
            .keyboardShortcut("z")
            .disabled(!(text?.canUndo ?? (h?.canUndo == true || window.hasEditToCancel)))
            Button("Redo") {
                if !TextResponder.send(Selector(("redo:"))) { s?.redo() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!(text?.canRedo ?? h?.canRedo ?? false))
        }
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { if !TextResponder.send(#selector(NSText.cut(_:))) { s?.cut() } }
                .keyboardShortcut("x")
                .textEditingMenuItem(for: s, because: a?.cutPixels, inText: \.copyReason)
            Button("Copy") { if !TextResponder.send(#selector(NSText.copy(_:))) { s?.copy() } }
                .keyboardShortcut("c")
                .textEditingMenuItem(for: s, because: a?.copyPixels ?? a?.copy, inText: \.copyReason)
            DocumentItems(session: s) {
                Button("Copy Merged") { s?.copy(merged: true) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabledMenuItem(because: a?.copyMergedPixels)
            }
            Button("Paste") { if !TextResponder.send(#selector(NSText.paste(_:))) { s?.paste() } }
                .keyboardShortcut("v")
                .textEditingMenuItem(for: s, because: s?.clipboardPasteReason, inText: \.pasteReason)
            DocumentItems(session: s) {
                Button("Clear") { s?.clearSelectedPixels() }
                    .disabledMenuItem(because: a?.clearPixels)
                Divider()
                Button("Fill…") { s?.activeDialog = .fill }
                    .keyboardShortcut(FunctionKey.f5, modifiers: .shift)
                    .disabledMenuItem(because: a?.fill)
                // DOCK & WORKSPACE: Pattern commands
                Button("Fill with Pattern") { s?.fillSelectionWithCurrentPattern() }
                    .disabledMenuItem(because: a?.patternFill ?? (PatternPresetStore.shared.selectedPattern == nil ? "Define a pattern first." : nil))
                Button("Define Pattern…") { s?.promptDefinePattern() }
                    .disabledMenuItem(because: s?.inkReason(.pattern) ?? a?.definePattern)
                Button("Stroke…") { s?.activeDialog = .stroke }
                    .disabledMenuItem(because: a?.stroke)
                Divider()
                Button(s?.transformTitles.free ?? "Free Transform") { s?.beginLayerTransform() }
                    .keyboardShortcut("t")
                    .disabledMenuItem(because: s == nil ? "Open a document first." : s?.layerTransformReason())
                Menu(s?.transformTitles.submenu ?? "Transform") {
                    Button("Again") { s?.transformAgain() }
                        .keyboardShortcut("t", modifiers: [.command, .shift])
                        .disabledMenuItem(because: s == nil ? "Open a document first." : s?.transformAgainReason)
                    Divider()
                    ForEach(TransformMode.allCases, id: \.self) { mode in
                        Button(mode.title) { s?.beginLayerTransform(mode) }
                            .disabledMenuItem(because: s == nil ? "Open a document first." : s?.layerTransformReason(mode))
                    }
                    Divider()
                    ForEach(LayerTurn.allCases, id: \.self) { turn in
                        Button(turn.title) { s?.turnActiveLayer(turn) }
                            .disabledMenuItem(because: s == nil ? "Open a document first." : s?.turnReason)
                    }
                    Divider()
                    Button("Flip Horizontal") { s?.flipActiveLayer(horizontal: true) }
                        .disabledMenuItem(because: s == nil ? "Open a document first." : s?.flipReason)
                    Button("Flip Vertical") { s?.flipActiveLayer(horizontal: false) }
                        .disabledMenuItem(because: s == nil ? "Open a document first." : s?.flipReason)
                }
            }
        }
        CommandGroup(replacing: .textEditing) {
            if let s, s.isConvertingMode, s.inkConversion != nil {
                Button("Cancel Conversion") { s.cancelInkConversion() }
            }
            Button("Color Settings…") { ColorSettingsWindow.show() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            DocumentItems(session: s) {
                Button("Assign Profile…") { s?.activeDialog = .colorProfile(convert: false) }
                    .disabledMenuItem(because: s == nil ? "Open a document first." : s?.profileCommandReason(.assign))
                Button("Convert to Profile…") { s?.activeDialog = .colorProfile(convert: true) }
                    .disabledMenuItem(because: s == nil ? "Open a document first." : s?.profileCommandReason(.convert))
            }
        }
    }
}

// MARK: - Image

struct ImageCommands: Commands {

    /// Adjustment shortcuts.
    static func shortcut(_ k: AdjustmentKind) -> (KeyEquivalent, EventModifiers)? {
        switch k {
        case .levels: ("l", .command)
        case .curves: ("m", .command)
        case .hueSaturation: ("u", .command)
        case .colorBalance: ("b", .command)
        case .blackAndWhite: ("b", [.command, .option, .shift])
        case .invert: ("i", .command)
        case .desaturate: ("u", [.command, .shift])
        default: nil
        }
    }

    @ViewBuilder static func modeItems(for s: EditorSession?) -> some View {
        let mode = s?.menuFacts.colorMode ?? .rgb
        let depth = s?.menuFacts.bitDepth ?? .eight
        ForEach(ColorMode.allCases) { choice in
            Toggle(choice.displayName, isOn: Binding(
                get: { choice == mode },
                set: { if $0 { s?.changeMode(to: choice, depth: depth) } }
            ))
        }
        Divider()
        ForEach(BitDepth.allCases) { choice in
            let supported = mode.supportedDepths.contains(choice)
            Toggle(choice.displayName, isOn: Binding(
                get: { choice == depth },
                set: { if $0 { s?.changeMode(to: mode, depth: choice) } }
            ))
            .disabled(!supported)
            .help(supported ? "" : "\(mode.displayName) does not support \(choice.displayName.lowercased()).")
        }
    }

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Image") {
            DocumentItems(session: s) {
                Menu("Mode") { Self.modeItems(for: s) }
                .disabled(s?.isConvertingMode == true)
                Menu("Adjustments") {
                    ForEach(Array(AdjustmentKind.menuSections.enumerated()), id: \.offset) { i, section in
                        if i > 0 { Divider() }
                        ForEach(section) { kind in
                            let title = kind.displayName + (kind.isParameterless ? "" : "…")
                            if let (key, mods) = Self.shortcut(kind) {
                                Button(title) { s?.runAdjustment(kind) }.keyboardShortcut(key, modifiers: mods)
                                    .disabledMenuItem(because: a?.filterTarget ?? s?.adjustmentReason(kind, observed: true))
                            } else {
                                Button(title) { s?.runAdjustment(kind) }
                                    .disabledMenuItem(because: a?.filterTarget ?? s?.adjustmentReason(kind, observed: true))
                            }
                        }
                    }
                }
                Divider()
                Button("Image Size…") { s?.activeDialog = .imageSize }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .disabledMenuItem(because: s?.inkReason(.imageSize))
                Button("Canvas Size…") { s?.activeDialog = .canvasSize }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabledMenuItem(because: s?.inkReason(.canvasSize))
                Menu("Image Rotation") {
                    Button("180°") { s?.rotateCanvas(.half) }
                    Button("90° Clockwise") { s?.rotateCanvas(.clockwise90) }
                    Button("90° Counter Clockwise") { s?.rotateCanvas(.counterClockwise90) }
                    Button("Arbitrary…") { s?.activeDialog = .rotateCanvas }
                        .disabledMenuItem(because: s?.inkReason(.rotate))
                    Divider()
                    Button("Flip Canvas Horizontal") { s?.flipCanvas(horizontal: true) }
                    Button("Flip Canvas Vertical") { s?.flipCanvas(horizontal: false) }
                }
                .disabledMenuItem(because: s?.menuFacts.colorMode == .cmyk ? s?.inkReason(.transform) : nil)
                Button("Crop") { s?.cropToSelection() }
                    .disabledMenuItem(because: s?.inkReason(.crop) ?? a?.needsSelectionAfterPendingEdits)
                Button("Trim") { s?.trimTransparent() }
                    .disabledMenuItem(because: s?.inkReason(.trim))
                Divider()
                Button("Duplicate") { s?.duplicateDocument() }
            }
        }
    }
}

// MARK: - Layer

struct LayerCommands: Commands {
    private static let anchors: [LayerAlignment.Anchor] = [
        .top, .verticalCenter, .bottom, .left, .horizontalCenter, .right,
    ]

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        // Titles come from `menuFacts`; actions read the active layer when chosen, so selecting a layer
        // doesn't rebuild the menu bar.
        let facts = s?.menuFacts
        let activeID: () -> LayerID? = { s?.document.activeLayerID }
        CommandMenu("Layer") {
            DocumentItems(session: s) {
                Menu("New") {
                    Button("Layer") { s?.newLayer() }.keyboardShortcut("n", modifiers: [.command, .shift])
                    Button("Group") { s?.newGroup() }
                    Divider()
                    Button("Layer via Copy") { s?.layerVia(cut: false) }.keyboardShortcut("j")
                        .disabledMenuItem(because: a?.copyPixels ?? a?.copy)
                    Button("Layer via Cut") { s?.layerVia(cut: true) }.keyboardShortcut("j", modifiers: [.command, .shift])
                        .disabledMenuItem(because: a?.cutPixels)
                }
                Button("Duplicate Layer") { s?.duplicateActiveLayer() }.disabled(a?.needsLayer != nil)
                Button("Delete Layer") { s?.deleteSelectedLayers() }.disabledMenuItem(because: a?.deleteLayer)
                Divider()
                LayerStyleMenu(session: s)
                    .disabledMenuItem(because: s?.inkReason(.layerEffects))
                Menu("New Fill Layer") {
                    Button("Solid Color") {
                        guard let s else { return }
                        s.finishColorSamples()
                        s.addSolidColorLayer(s.foregroundColor)
                    }
                    Button("Gradient") { s?.addGradientFillLayer() }
                    Button("Pattern") { s?.addPatternFillLayer() }
                        .disabledMenuItem(because: s?.newPatternFillReason)
                        .keepsHelpInMenuWithHelp()
                }
                .disabledMenuItem(because: a?.newEffectLayer)
                Menu("New Adjustment Layer") {
                    ForEach(Array(AdjustmentKind.menuSections.enumerated()), id: \.offset) { i, section in
                        if i > 0 { Divider() }
                        ForEach(section.filter(\.supportsLayer)) { kind in
                            Button(kind.displayName) {
                                s?.addAdjustmentLayer(kind.defaultValue, clipToBelow: ClickModifiers.option)
                            }
                        }
                    }
                }
                .disabledMenuItem(because: a?.newEffectLayer)
                Divider()
                Menu("Layer Mask") {
                    Button("Reveal All") { if let id = activeID() { s?.addMask(id, .revealAll) } }.disabledMenuItem(because: a?.canAddMask)
                    Button("Hide All") { if let id = activeID() { s?.addMask(id, .hideAll) } }.disabledMenuItem(because: a?.canAddMask)
                    Button("Reveal Selection") { if let id = activeID() { s?.addMask(id, .revealSelection) } }
                        .disabledMenuItem(because: a?.canAddMask ?? a?.needsSelectionAfterPendingEdits)
                    Button("Hide Selection") { if let id = activeID() { s?.addMask(id, .hideSelection) } }
                        .disabledMenuItem(because: a?.canAddMask ?? a?.needsSelectionAfterPendingEdits)
                    Divider()
                    Button("Delete") { if let id = activeID() { s?.deleteMask(id) } }.disabledMenuItem(because: a?.hasMask)
                    Button("Apply") { if let id = activeID() { s?.applyMask(id) } }.disabledMenuItem(because: a?.applyMask)
                    Divider()
                    let enabled = facts?.maskEnabled ?? true
                    Button(enabled ? "Disable" : "Enable") { if let id = activeID() { s?.setMaskEnabled(id, !enabled) } }
                        .disabledMenuItem(because: a?.hasMask)
                }
                .disabled(a?.needsLayer != nil)
                Menu("Vector Mask") {
                    let mask = facts?.vectorMask ?? .init()
                    Button("Reveal All") { if let id = activeID() { s?.addVectorMask(id) } }.disabledMenuItem(because: mask.addReason)
                    Button("Current Path") { s?.addVectorMaskFromPath() }.disabledMenuItem(because: mask.addFromPathReason)
                    Divider()
                    Button("Delete") { if let id = activeID() { s?.deleteVectorMask(id) } }.disabledMenuItem(because: mask.editReason)
                    Button("Rasterize") { if let id = activeID() { s?.rasterizeVectorMask(id) } }
                        .disabledMenuItem(because: mask.rasterizeReason)
                    Divider()
                    Button(mask.isEnabled ? "Disable" : "Enable") { if let id = activeID() { s?.toggleVectorMaskEnabled(id) } }
                        .disabledMenuItem(because: mask.editReason)
                    Button(mask.isLinked ? "Unlink" : "Link") { if let id = activeID() { s?.toggleVectorMaskLinked(id) } }
                        .disabledMenuItem(because: mask.editReason)
                }
                .disabled(a?.needsLayer != nil)
                Button(facts?.isClippingMask == true ? "Release Clipping Mask" : "Create Clipping Mask") {
                    if let id = activeID() { s?.toggleClippingMask(id) }
                }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabledMenuItem(because: facts?.clippingMaskReason)
                Divider()
                Button("Group Layers") { s?.groupSelectedLayers() }.keyboardShortcut("g").disabledMenuItem(because: a?.group)
                Button("Ungroup Layers") { if let id = activeID() { s?.ungroup(id) } }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabledMenuItem(because: a?.ungroup)
                Menu("Arrange") {
                    Button("Bring to Front") { s?.arrangeActiveLayer(.front) }
                        .keyboardShortcut("]", modifiers: [.command, .shift]).disabledMenuItem(because: a?.arrange(up: true))
                    Button("Bring Forward") { s?.arrangeActiveLayer(.forward) }
                        .keyboardShortcut("]").disabledMenuItem(because: a?.arrange(up: true))
                    Button("Send Backward") { s?.arrangeActiveLayer(.backward) }
                        .keyboardShortcut("[").disabledMenuItem(because: a?.arrange(up: false))
                    Button("Send to Back") { s?.arrangeActiveLayer(.back) }
                        .keyboardShortcut("[", modifiers: [.command, .shift]).disabledMenuItem(because: a?.arrange(up: false))
                }
                .disabled(a?.needsLayer != nil)
                Divider()
                Menu("Align") {
                    alignmentItems(Self.anchors.map(LayerAlignment.Operation.align), in: s)
                }
                Menu("Distribute") {
                    alignmentItems(Self.anchors.map(LayerAlignment.Operation.distribute), in: s)
                    Divider()
                    alignmentItems([.spacing(.horizontal), .spacing(.vertical)], in: s)
                }
                Divider()
                Button("Rasterize") { if let id = activeID() { s?.rasterizeLayer(id) } }.disabledMenuItem(because: a?.rasterize)
                Button("Update Effects and Fills") { s?.updateEffectsAndFills() }
                    .disabledMenuItem(because: s?.updateEffectsAndFillsReason,
                                      help: "The picture may change. Earlier versions of Chroma may not open the saved file.")
                Divider()
                Button("Merge Down") { s?.mergeDown() }.keyboardShortcut("e").disabledMenuItem(because: a?.mergeDown)
                Button("Merge Visible") { s?.mergeVisible() }.keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabledMenuItem(because: facts?.mergeVisibleReason)
                Button("Flatten Image") { s?.flattenImage() }.disabledMenuItem(because: a?.flatten)
            }
        }
    }

    private func alignmentItems(_ operations: [LayerAlignment.Operation], in session: EditorSession?) -> some View {
        ForEach(operations, id: \.self) { operation in
            Button(operation.menuTitle) { session?.alignLayers(operation) }
                .disabledMenuItem(because: session?.layerAlignmentReason(operation))
        }
    }
}

// MARK: - Select

extension EditorSession.Availability {
    /// Only for commands that finish pending matches and check the resulting selection before acting.
    var needsSelectionAfterPendingEdits: String? {
        MenuWindowState.shared.pendingSelectionMatch == session.id ? nil : needsSelection
    }

    fileprivate var reselectAfterPendingEdits: String? {
        MenuWindowState.shared.pendingSelectionMatch == session.id ? nil : reselect
    }
}

struct SelectCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Select") {
            Button("All") { if !TextResponder.send(#selector(NSText.selectAll(_:))) { s?.selectAll() } }
                .keyboardShortcut("a")
                .textEditingMenuItem(for: s, because: a?.makeSelection)
            DocumentItems(session: s) {
                Button("Deselect") { s?.deselect() }.keyboardShortcut("d").disabledMenuItem(because: a?.needsSelectionAfterPendingEdits)
                Button("Reselect") { s?.reselect() }.keyboardShortcut("d", modifiers: [.command, .shift]).disabledMenuItem(because: a?.reselectAfterPendingEdits)
                Button("Inverse") { s?.invertSelection() }.keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabledMenuItem(because: a?.makeSelection)
                Button("Subject") { s?.selectSubject() }.disabledMenuItem(because: a?.makeSelection)
                Divider()
                Button("Color Range…") { s?.activeDialog = .colorRange }
                    .disabledMenuItem(because: s?.inkReason(.colorSelection) ?? a?.makeSelection)
                Button("Select and Mask…") { s?.activeDialog = .selectAndMask }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabledMenuItem(because: a?.needsSelectionAfterPendingEdits)
                Divider()
                Menu("Modify") {
                    Button("Border…") { s?.activeDialog = .modifySelection(.border) }
                    Button("Smooth…") { s?.activeDialog = .modifySelection(.smooth) }
                    Button("Expand…") { s?.activeDialog = .modifySelection(.expand) }
                    Button("Contract…") { s?.activeDialog = .modifySelection(.contract) }
                    Button("Feather…") { s?.activeDialog = .modifySelection(.feather) }
                        .keyboardShortcut(FunctionKey.f6, modifiers: .shift)
                }
                .disabledMenuItem(because: a?.needsSelectionAfterPendingEdits)
                Button("Grow") { s?.growSelection(similar: false) }
                    .disabledMenuItem(because: s?.inkReason(.colorSelection) ?? a?.needsSelectionAfterPendingEdits)
                Button("Similar") { s?.growSelection(similar: true) }
                    .disabledMenuItem(because: s?.inkReason(.colorSelection) ?? a?.needsSelectionAfterPendingEdits)
                Divider()
                Button("Load Selection from Layer") { s?.loadSelectionFromActiveLayer() }.disabledMenuItem(because: a?.loadSelection)
            }
        }
    }
}

// MARK: - Filter

struct FilterCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Filter") {
            DocumentItems(session: s) {
                Button(s?.lastFilter.map { "Last Filter (\($0.kind.displayName))" } ?? "Last Filter") { s?.applyLastFilter() }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                    .disabledMenuItem(because: a?.lastFilter ?? a?.filterTarget ?? s?.filterReason(s?.lastFilter?.kind, observed: true))
                Divider()
                ForEach(FilterCategory.allCases) { category in
                    Menu(category.rawValue) {
                        ForEach(FilterKind.allCases.filter { $0.category == category }) { kind in
                            Button(kind.displayName + (kind.isParameterless ? "" : "…")) { s?.runFilter(kind) }
                                .disabledMenuItem(because: a?.filterTarget ?? s?.filterReason(kind, observed: true))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - View

struct ViewCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let window = MenuWindowState.shared.documentWindow
        let documentWindow = { s.flatMap(SessionWindows.shared.window(for:)) }
        // View belongs after Filter. SwiftUI places the system View menu after Edit, so the view commands
        // live in our own View menu and `MainMenu` hides the emptied system one (in place: moving
        // SwiftUI's menu items breaks its updates).
        CommandGroup(replacing: .toolbar) {}
        CommandGroup(replacing: .sidebar) {}
        CommandMenu("View") {
            DocumentItems(session: s) {
                // `viewLimits`, not `viewport` or `viewSummary`: panning and zoom animations must not rebuild the menu bar.
                Button("Zoom In") { s?.zoomIn() }.keyboardShortcut("=").disabled(!(s?.viewLimits.canZoomIn ?? false))
                Button("Zoom Out") { s?.zoomOut() }.keyboardShortcut("-").disabled(!(s?.viewLimits.canZoomOut ?? false))
                Button("Fit on Screen") { s?.fitOnScreen() }.keyboardShortcut("0")
                Button("100%") { s?.actualPixels() }.keyboardShortcut("1")
                Button("Reset View Rotation") { s?.resetViewRotation() }
                    .keyboardShortcut(.escape, modifiers: [.command, .option])
                    .disabledMenuItem(because: s?.resetViewRotationReason)
                Button("Reset Exposure") { s?.setViewExposure(0) }
                    .disabledMenuItem(because: s?.resetExposureReason)
                Divider()
                PixelAspectRatioMenu(session: s)
                Toggle("Pixel Grid", isOn: Binding(get: { s?.showPixelGrid ?? false }, set: { s?.showPixelGrid = $0 }))
                    .keyboardShortcut("'", modifiers: [.command, .option])
                Toggle("Rulers", isOn: Binding(get: { s?.showRulers ?? false }, set: { s?.showRulers = $0 }))
                    .keyboardShortcut("r")
            }
            Menu("Ruler Units") {
                ForEach(LengthUnit.allCases) { u in
                    Toggle(u.label, isOn: Binding(get: { CanvasPreferences.shared.rulerUnit == u }, set: { if $0 { CanvasPreferences.shared.rulerUnit = u } }))
                }
            }
            DocumentItems(session: s) {
                Toggle("Extras", isOn: Binding(get: { s?.showExtras ?? false }, set: { s?.showExtras = $0 }))
                    .keyboardShortcut("h")
                Toggle("Grid", isOn: Binding(get: { s?.showGrid ?? false }, set: { s?.showGrid = $0 }))
                    .keyboardShortcut("'")
                Toggle("Guides", isOn: Binding(get: { s?.showGuides ?? false }, set: { s?.showGuides = $0 }))
                    .keyboardShortcut(";")
                Toggle("Lock Guides", isOn: Binding(get: { s?.guidesLocked ?? false }, set: { s?.guidesLocked = $0 }))
                    .keyboardShortcut(";", modifiers: [.command, .option])
                Button("New Guide…") { s?.activeDialog = .newGuide }
                    .disabledMenuItem(because: s == nil ? "Open a document first." : s?.newGuideUnavailableReason)
                Button("Clear Guides") { s?.clearGuides() }.disabled(s?.availability.clearGuides != nil)
            }
            Menu("Show") {
                Toggle("Smart Guides", isOn: Binding(get: { SnapPreferences.shared.settings.showsSmartGuides },
                                                     set: { on in
                    SnapPreferences.shared.settings.showsSmartGuides = on
                    if on { s?.showExtras = true }
                }))
                Toggle("Slices", isOn: markBinding(\.showsSlices, session: s))
                Toggle("Color Samplers", isOn: markBinding(\.showsColorSamplers, session: s))
                Toggle("Artboard Outlines", isOn: markBinding(\.showsArtboardOutlines, session: s))
            }
            Button("Grid & Guides…") { AppModel.shared.showSettings(.unitsAndGrid) }
            Divider()
            Toggle("Snap", isOn: snapBinding(\.isEnabled))
                .keyboardShortcut(";", modifiers: [.command, .shift])
            Menu("Snap To") {
                Toggle("Guides", isOn: snapBinding(\.toGuides))
                Toggle("Layers", isOn: snapBinding(\.toLayers))
                Toggle("Document Bounds", isOn: snapBinding(\.toDocumentBounds))
                Toggle("Grid", isOn: snapBinding(\.toGrid))
                Divider()
                Button("All") { setSnapTargets(true) }
                Button("None") { setSnapTargets(false) }
            }
            Divider()
            Button(PerformanceHUDSettings.shared.isVisible ? "Hide Performance HUD" : "Show Performance HUD") {
                PerformanceHUDSettings.shared.isVisible.toggle()
            }
            DocumentItems(session: s) {
                // The document's window, which the titles describe, even while a settings window is key.
                Button(window.showsTabBar ? "Hide Tab Bar" : "Show Tab Bar") { documentWindow()?.toggleTabBar(nil) }
                    .disabled(window.hasSeveralTabs)
                Button(window.isFullScreen ? "Exit Full Screen" : "Enter Full Screen") { documentWindow()?.toggleFullScreen(nil) }
            }
        }
    }
}

extension ViewCommands {
    /// App-wide snapping settings (they apply to every window, so they stay enabled without a document).
    private func snapBinding(_ kp: WritableKeyPath<SnapSettings, Bool>) -> Binding<Bool> {
        Binding(get: { SnapPreferences.shared.settings[keyPath: kp] }, set: { SnapPreferences.shared.settings[keyPath: kp] = $0 })
    }

    private func markBinding(_ keyPath: ReferenceWritableKeyPath<CanvasMarkPreferences, Bool>, session: EditorSession?) -> Binding<Bool> {
        let marks = CanvasMarkPreferences.shared
        return Binding(get: { marks[keyPath: keyPath] }, set: { on in
            marks[keyPath: keyPath] = on
            if on { session?.showExtras = true }
        })
    }

    private func setSnapTargets(_ on: Bool) {
        var s = SnapPreferences.shared.settings
        s.toGuides = on; s.toLayers = on; s.toDocumentBounds = on; s.toGrid = on
        SnapPreferences.shared.settings = s
    }
}

// MARK: - Window

struct WindowCommands: Commands {
    let app: AppModel
    private var layout: WorkspaceLayout { .shared }

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        CommandGroup(before: .windowList) {
            ForEach(PanelKind.allCases) { p in
                Toggle(p.title, isOn: Binding(get: { layout.isVisible(p) }, set: { _ in layout.toggle(p) }))
            }
            Divider()
            DocumentItems(session: s) {
                Button(s?.panelsHidden == true ? "Show Panels" : "Hide Panels") { s?.panelsHidden.toggle() }
            }
            Button("Reset Workspace") { layout.reset(); s?.panelsHidden = false; s?.dockHidden = false }
            Divider()
        }
    }
}

// MARK: - Help

struct HelpCommands: Commands {
    let app: AppModel

    private func present(_ r: DialogRequest) {
        if let s = commandTarget(AppModel.shared.activeSession) { s.activeDialog = r } else {
            app.openStartWindow?()
            app.startSession.activeDialog = r
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Chroma") { present(.about) }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { present(.keyboardShortcuts) }
                .keyboardShortcut("/", modifiers: [.command, .option, .shift])
        }
    }
}
