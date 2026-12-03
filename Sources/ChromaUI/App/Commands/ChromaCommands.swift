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
    var lastFilter: FilterKind?
    var hasLastSelection = false
    var canZoomIn = false
    var canZoomOut = false
    var rotated = false
    var rulers = false
    var guides = false
    var guidesLocked = false
    var grid = false
    var rulerUnit = LengthUnit.pixels
    var pixelGrid = false
    var panelsHidden = false
    var hiddenPanels: Set<String> = []
    var recents: [URL] = []
    var sessionCount = 0
    var snap = SnapSettings()
    var performanceHUD = false
    /// Type menu: whether the target text layer is paragraph text (nil: no text layer).
    var paragraphText: Bool?

    @MainActor init(_ app: AppModel) {
        sessionCount = app.sessions.count
        recents = RecentDocuments.shared.urls
        hiddenPanels = WorkspaceLayout.shared.hiddenPanels
        snap = SnapPreferences.shared.settings
        performanceHUD = PerformanceHUDSettings.shared.isVisible
        rulerUnit = CanvasPreferences.shared.rulerUnit
        guard let s = app.activeSession else { return }
        session = s.id
        structure = s.structureRevision
        historyIndex = s.history.currentIndex
        historyCount = s.history.entries.count
        hasDialog = s.activeDialog != nil
        isSaving = s.isSaving
        lastFilter = s.lastFilter?.kind
        hasLastSelection = s.lastSelection != nil
        canZoomIn = s.viewSummary.canZoomIn
        canZoomOut = s.viewSummary.canZoomOut
        rotated = s.viewSummary.isRotated
        rulers = s.showRulers
        guides = s.showGuides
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

/// Standard text editing actions win while a text field has focus (⌘C in a field copies text).
@MainActor
enum TextResponder {
    static var isActive: Bool {
        guard let r = NSApp.keyWindow?.firstResponder else { return false }
        return r is NSText
    }
    /// Sends `selector` to the focused text field. Returns false when no text field is focused.
    @discardableResult
    static func send(_ selector: Selector) -> Bool {
        guard isActive else { return false }
        return NSApp.sendAction(selector, to: nil, from: nil)
    }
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
            Button("Save") { if let s { DocumentActions.save(s) } }
                .keyboardShortcut("s")
                .disabled(s == nil || s?.isSaving == true)
            Button("Save As…") { if let s { DocumentActions.saveAs(s) } }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(s == nil || s?.isSaving == true)
        }
        CommandGroup(replacing: .importExport) {
            Menu("Export") {
                Button("Quick Export as PNG") { if let s { DocumentActions.quickExportPNG(s) } }
                    .keyboardShortcut("'", modifiers: [.command, .option, .shift])
                    .disabled(because: s == nil ? "Open a document to export." :
                        s?.quickPNGReason)
                Button("Export As…") { s?.activeDialog = .export }
                    .keyboardShortcut("w", modifiers: [.command, .option, .shift])
                    .disabled(s == nil)
                Button("Artboards to Files…") { if let s { SliceExport.run(s, batch: .artboards) } }
                    .disabled(because: s?.menuFacts.artboardExportReason ?? (s == nil ? "Open a document to export." : nil))
                Button("Export Slices…") { if let s { SliceExport.run(s) } }
                    .disabled(because: s.flatMap { SliceExport.unavailableReason(in: $0.snapshot) }
                              ?? (s == nil ? "Open a document to export." : nil))
            }
        }
        CommandGroup(replacing: .printItem) {}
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
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                if !TextResponder.send(Selector(("undo:"))) { s?.undo() }
            }
            .keyboardShortcut("z")
            .disabled(!TextResponder.isActive && (!(h?.canUndo ?? false) && !(s?.activeTool.hasPendingState ?? false)))
            Button("Redo") {
                if !TextResponder.send(Selector(("redo:"))) { s?.redo() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!TextResponder.isActive && (!(h?.canRedo ?? false)))
        }
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { if !TextResponder.send(#selector(NSText.cut(_:))) { s?.cut() } }
                .keyboardShortcut("x")
                .disabled(s == nil)
                .disabled(because: TextResponder.isActive ? nil : a?.cutPixels)
            Button("Copy") { if !TextResponder.send(#selector(NSText.copy(_:))) { s?.copy() } }
                .keyboardShortcut("c")
                .disabled(s == nil)
                .disabled(because: TextResponder.isActive ? nil : (a?.copyPixels ?? a?.copy))
            Button("Copy Merged") { s?.copy(merged: true) }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(s == nil)
                .disabled(because: s?.inkReason(.copyMerged))
            Button("Paste") { if !TextResponder.send(#selector(NSText.paste(_:))) { s?.paste() } }
                .keyboardShortcut("v")
                .disabled(s == nil && !TextResponder.isActive)
                .disabled(because: TextResponder.isActive ? nil : s?.clipboardPasteReason)
            Button("Clear") { s?.clearSelectedPixels() }
                .disabled(because: a?.clearPixels)
            Divider()
            Button("Fill…") { s?.activeDialog = .fill }
                .keyboardShortcut(FunctionKey.f5, modifiers: .shift)
                .disabled(because: a?.exactPixelEdit)
            // DOCK & WORKSPACE: Pattern commands
            Button("Fill with Pattern") { s?.fillSelectionWithCurrentPattern() }
                .disabled(a?.exactPixelEdit != nil || PatternPresetStore.shared.selectedPattern == nil)
                .disabled(because: s?.inkReason(.patternFill))
            Button("Define Pattern…") { s?.promptDefinePattern() }
                .disabled(s == nil || a?.needsLayer != nil)
                .disabled(because: s?.inkReason(.pattern))
            Button("Stroke…") { s?.activeDialog = .stroke }
                .disabled(because: a?.needsSelection ?? a?.exactPixelEdit)
                .disabled(because: s?.menuFacts.colorMode == .cmyk ? s?.inkReason(.stroke) : nil)
            Divider()
            Button("Free Transform") { if let s { SelectionTools.beginFreeTransform(s) } }
                .keyboardShortcut("t")
                .disabled(a?.needsLayer != nil)
                .disabled(because: s?.inkReason(.freeTransform))
            Menu("Transform") {
                Button("Flip Horizontal") { s?.flipActiveLayer(horizontal: true) }
                Button("Flip Vertical") { s?.flipActiveLayer(horizontal: false) }
            }
            .disabled(a?.needsLayer != nil)
            .disabled(because: s?.menuFacts.colorMode == .cmyk ? s?.inkReason(.transform) : nil)
        }
        CommandGroup(replacing: .textEditing) {
            if let s, s.isConvertingMode, s.inkConversion != nil {
                Button("Cancel Conversion") { s.cancelInkConversion() }
            }
            Button("Color Settings…") { ColorSettingsWindow.show() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Assign Profile…") { s?.activeDialog = .colorProfile(convert: false) }
                .disabled(because: s == nil ? "Open a document first." : s?.profileCommandReason(.assign))
            Button("Convert to Profile…") { s?.activeDialog = .colorProfile(convert: true) }
                .disabled(because: s == nil ? "Open a document first." : s?.profileCommandReason(.convert))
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
            .disabled(because: s?.modeChangeReason(to: choice, depth: depth, observed: true))
        }
        Divider()
        ForEach(BitDepth.allCases) { choice in
            let supported = mode.supportedDepths.contains(choice)
            Toggle(choice.displayName, isOn: Binding(
                get: { choice == depth },
                set: { if $0 { s?.changeMode(to: mode, depth: choice) } }
            ))
            .disabled(!supported)
            .disabled(because: s?.modeChangeReason(to: mode, depth: choice, observed: true))
            .help(supported ? "" : "\(mode.displayName) does not support \(choice.displayName.lowercased()).")
        }
    }

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Image") {
            Menu("Mode") { Self.modeItems(for: s) }
            .disabled(s == nil || s?.isConvertingMode == true)
            Menu("Adjustments") {
                ForEach(Array(AdjustmentKind.menuSections.enumerated()), id: \.offset) { i, section in
                    if i > 0 { Divider() }
                    ForEach(section) { kind in
                        let title = kind.displayName + (kind.isParameterless ? "" : "…")
                        if let (key, mods) = Self.shortcut(kind) {
                            Button(title) { s?.runAdjustment(kind) }.keyboardShortcut(key, modifiers: mods)
                                .disabled(because: s?.adjustmentReason(kind, observed: true))
                        } else {
                            Button(title) { s?.runAdjustment(kind) }
                                .disabled(because: s?.adjustmentReason(kind, observed: true))
                        }
                    }
                }
            }
            .disabled(s == nil || a?.exactPixelEdit != nil)
            Divider()
            Button("Image Size…") { s?.activeDialog = .imageSize }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(s == nil)
                .disabled(because: s?.inkReason(.imageSize))
            Button("Canvas Size…") { s?.activeDialog = .canvasSize }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(s == nil)
                .disabled(because: s?.inkReason(.canvasSize))
            Menu("Image Rotation") {
                Button("180°") { s?.rotateCanvas(.half) }
                Button("90° Clockwise") { s?.rotateCanvas(.clockwise90) }
                Button("90° Counter Clockwise") { s?.rotateCanvas(.counterClockwise90) }
                Button("Arbitrary…") { s?.activeDialog = .rotateCanvas }
                    .disabled(because: s?.inkReason(.rotate))
                Divider()
                Button("Flip Canvas Horizontal") { s?.flipCanvas(horizontal: true) }
                Button("Flip Canvas Vertical") { s?.flipCanvas(horizontal: false) }
            }
            .disabled(s == nil)
            .disabled(because: s?.menuFacts.colorMode == .cmyk ? s?.inkReason(.transform) : nil)
            Button("Crop") { s?.cropToSelection() }
                .disabled(a?.needsSelection != nil)
                .disabled(because: s?.menuFacts.colorMode == .cmyk ? s?.inkReason(.transform) : nil)
            Button("Trim") { s?.trimTransparent() }
                .disabled(s == nil)
                .disabled(because: s?.inkReason(.transform))
            Divider()
            Button("Duplicate") { s?.duplicateDocument() }
                .disabled(s == nil)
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
            Menu("New") {
                Button("Layer…") { s?.newLayer() }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Group") { s?.newGroup() }
                Divider()
                Button("Layer via Copy") { s?.layerVia(cut: false) }.keyboardShortcut("j")
                    .disabled(because: a?.copyPixels ?? a?.copy)
                Button("Layer via Cut") { s?.layerVia(cut: true) }.keyboardShortcut("j", modifiers: [.command, .shift])
                    .disabled(because: a?.cutPixels)
            }
            .disabled(s == nil)
            Button("Duplicate Layer") { s?.duplicateActiveLayer() }.disabled(a?.needsLayer != nil)
            Button("Delete Layer") { s?.deleteSelectedLayers() }.disabled(because: a?.deleteLayer)
            Divider()
            LayerStyleMenu(session: s)
                .disabled(because: s?.inkReason(.layerEffects))
            Menu("New Fill Layer") {
                Button("Solid Color…") {
                    guard let s else { return }
                    s.addSolidColorLayer(s.foregroundColor)
                }
            }
            .disabled(s == nil)
            .disabled(because: s?.inkReason(.adjustmentLayer))
            Menu("New Adjustment Layer") {
                ForEach(Array(AdjustmentKind.menuSections.enumerated()), id: \.offset) { i, section in
                    if i > 0 { Divider() }
                    ForEach(section.filter(\.supportsLayer)) { kind in
                        Button(kind.displayName + "…") {
                            s?.addAdjustmentLayer(kind.defaultValue, clipToBelow: ClickModifiers.option)
                        }
                    }
                }
            }
            .disabled(s == nil)
            .disabled(because: s?.inkReason(.adjustmentLayer))
            Divider()
            Menu("Layer Mask") {
                Button("Reveal All") { if let id = activeID() { s?.addMask(id, .revealAll) } }.disabled(a?.canAddMask != nil)
                Button("Hide All") { if let id = activeID() { s?.addMask(id, .hideAll) } }.disabled(a?.canAddMask != nil)
                Button("Reveal Selection") { if let id = activeID() { s?.addMask(id, .revealSelection) } }
                    .disabled(a?.canAddMask != nil || a?.needsSelection != nil)
                Button("Hide Selection") { if let id = activeID() { s?.addMask(id, .hideSelection) } }
                    .disabled(a?.canAddMask != nil || a?.needsSelection != nil)
                Divider()
                Button("Delete") { if let id = activeID() { s?.deleteMask(id) } }.disabled(a?.hasMask != nil)
                Button("Apply") { if let id = activeID() { s?.applyMask(id) } }.disabled(because: a?.applyMask)
                Divider()
                let enabled = facts?.maskEnabled ?? true
                Button(enabled ? "Disable" : "Enable") { if let id = activeID() { s?.setMaskEnabled(id, !enabled) } }
                    .disabled(a?.hasMask != nil)
            }
            .disabled(a?.needsLayer != nil)
            Button(facts?.isClippingMask == true ? "Release Clipping Mask" : "Create Clipping Mask") {
                if let id = activeID() { s?.toggleClippingMask(id) }
            }
            .keyboardShortcut("g", modifiers: [.command, .option])
            .disabled(s == nil)
            .disabled(because: facts?.clippingMaskReason)
            Divider()
            Button("Group Layers") { s?.groupSelectedLayers() }.keyboardShortcut("g").disabled(a?.needsLayer != nil)
            Button("Ungroup Layers") { if let id = activeID() { s?.ungroup(id) } }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(a?.ungroup != nil)
            Menu("Arrange") {
                Button("Bring to Front") { s?.arrangeActiveLayer(.front) }
                    .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(a?.arrange(up: true) != nil)
                Button("Bring Forward") { s?.arrangeActiveLayer(.forward) }
                    .keyboardShortcut("]").disabled(a?.arrange(up: true) != nil)
                Button("Send Backward") { s?.arrangeActiveLayer(.backward) }
                    .keyboardShortcut("[").disabled(a?.arrange(up: false) != nil)
                Button("Send to Back") { s?.arrangeActiveLayer(.back) }
                    .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(a?.arrange(up: false) != nil)
            }
            .disabled(a?.needsLayer != nil)
            Divider()
            Menu("Align") {
                alignmentItems(Self.anchors.map(LayerAlignment.Operation.align), in: s)
            }
            .disabled(s == nil)
            Menu("Distribute") {
                alignmentItems(Self.anchors.map(LayerAlignment.Operation.distribute), in: s)
                Divider()
                alignmentItems([.spacing(.horizontal), .spacing(.vertical)], in: s)
            }
            .disabled(s == nil)
            Divider()
            Button("Rasterize") { if let id = activeID() { s?.rasterizeLayer(id) } }.disabled(a?.rasterize != nil)
            Divider()
            Button("Merge Down") { s?.mergeDown() }.keyboardShortcut("e").disabled(a?.mergeDown != nil)
            Button("Merge Visible") { s?.mergeVisible() }.keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(a?.mergeVisible != nil)
            Button("Flatten Image") { s?.flattenImage() }.disabled(a?.flatten != nil)
        }
    }

    private func alignmentItems(_ operations: [LayerAlignment.Operation], in session: EditorSession?) -> some View {
        ForEach(operations, id: \.self) { operation in
            Button(operation.menuTitle) { session?.alignLayers(operation) }
                .disabled(because: session?.layerAlignmentReason(operation))
        }
    }
}

// MARK: - Select

struct SelectCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Select") {
            Button("All") { if !TextResponder.send(#selector(NSText.selectAll(_:))) { s?.selectAll() } }
                .keyboardShortcut("a")
                .disabled(s == nil && !TextResponder.isActive)
            Button("Deselect") { s?.deselect() }.keyboardShortcut("d").disabled(a?.needsSelection != nil)
            Button("Reselect") { s?.reselect() }.keyboardShortcut("d", modifiers: [.command, .shift]).disabled(a?.reselect != nil)
            Button("Inverse") { s?.invertSelection() }.keyboardShortcut("i", modifiers: [.command, .shift]).disabled(s == nil)
            Button("Subject") { s?.selectSubject() }.disabled(s == nil)
            Divider()
            Button("Color Range…") { s?.activeDialog = .colorRange }.disabled(s == nil)
                .disabled(because: s?.inkReason(.colorSelection))
            Button("Select and Mask…") { s?.activeDialog = .selectAndMask }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(a?.needsSelection != nil)
            Divider()
            Menu("Modify") {
                Button("Border…") { s?.activeDialog = .modifySelection(.border) }
                Button("Smooth…") { s?.activeDialog = .modifySelection(.smooth) }
                Button("Expand…") { s?.activeDialog = .modifySelection(.expand) }
                Button("Contract…") { s?.activeDialog = .modifySelection(.contract) }
                Button("Feather…") { s?.activeDialog = .modifySelection(.feather) }
                    .keyboardShortcut(FunctionKey.f6, modifiers: .shift)
            }
            .disabled(a?.needsSelection != nil)
            Button("Grow") { s?.growSelection(similar: false) }.disabled(a?.needsSelection != nil)
                .disabled(because: s?.inkReason(.colorSelection))
            Button("Similar") { s?.growSelection(similar: true) }.disabled(a?.needsSelection != nil)
                .disabled(because: s?.inkReason(.colorSelection))
            Divider()
            Button("Load Selection from Layer") { s?.loadSelectionFromActiveLayer() }.disabled(a?.copy != nil)
        }
    }
}

// MARK: - Filter

struct FilterCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        let a = s?.availability
        CommandMenu("Filter") {
            Button(s?.lastFilter.map { "Last Filter (\($0.kind.displayName))" } ?? "Last Filter") { s?.applyLastFilter() }
                .keyboardShortcut("f", modifiers: [.command, .control])
                .disabled(a?.lastFilter != nil || a?.exactPixelEdit != nil)
                .disabled(because: s?.filterReason(s?.lastFilter?.kind, observed: true))
            Divider()
            ForEach(FilterCategory.allCases) { category in
                Menu(category.rawValue) {
                    ForEach(FilterKind.allCases.filter { $0.category == category }) { kind in
                        Button(kind.displayName + (kind.isParameterless ? "" : "…")) { s?.runFilter(kind) }
                            .disabled(because: s?.filterReason(kind, observed: true))
                    }
                }
                .disabled(a?.exactPixelEdit != nil)
            }
        }
    }
}

// MARK: - View

struct ViewCommands: Commands {

    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        // View belongs after Filter. SwiftUI places the system View menu after Edit, so the view commands
        // live in our own View menu and `MainMenuOrder` hides the emptied system one (in place: moving
        // SwiftUI's menu items breaks its updates).
        CommandGroup(replacing: .toolbar) {}
        CommandGroup(replacing: .sidebar) {}
        CommandMenu("View") {
            // `viewLimits`, not `viewport` or `viewSummary`: panning and zoom animations must not rebuild the menu bar.
            Button("Zoom In") { s?.zoomIn() }.keyboardShortcut("=").disabled(!(s?.viewLimits.canZoomIn ?? false))
            Button("Zoom Out") { s?.zoomOut() }.keyboardShortcut("-").disabled(!(s?.viewLimits.canZoomOut ?? false))
            Button("Fit on Screen") { s?.fitOnScreen() }.keyboardShortcut("0").disabled(s == nil)
            Button("100%") { s?.actualPixels() }.keyboardShortcut("1").disabled(s == nil)
            Button("Reset View Rotation") { s?.resetViewRotation() }
                .keyboardShortcut(.escape, modifiers: [.command, .option])
                .disabled(s == nil || s?.viewLimits.isRotated == false)
            Divider()
            PixelAspectRatioMenu(session: s)
            Toggle("Pixel Grid", isOn: Binding(get: { s?.showPixelGrid ?? false }, set: { s?.showPixelGrid = $0 }))
                .keyboardShortcut("'", modifiers: [.command, .option])
                .disabled(s == nil)
            Toggle("Rulers", isOn: Binding(get: { s?.showRulers ?? false }, set: { s?.showRulers = $0 }))
                .keyboardShortcut("r")
                .disabled(s == nil)
            Menu("Ruler Units") {
                ForEach(LengthUnit.allCases) { u in
                    Toggle(u.label, isOn: Binding(get: { CanvasPreferences.shared.rulerUnit == u }, set: { if $0 { CanvasPreferences.shared.rulerUnit = u } }))
                }
            }
            Toggle("Grid", isOn: Binding(get: { s?.showGrid ?? false }, set: { s?.showGrid = $0 }))
                .keyboardShortcut("'")
                .disabled(s == nil)
            Toggle("Guides", isOn: Binding(get: { s?.showGuides ?? false }, set: { s?.showGuides = $0 }))
                .keyboardShortcut(";")
                .disabled(s == nil)
            Toggle("Lock Guides", isOn: Binding(get: { s?.guidesLocked ?? false }, set: { s?.guidesLocked = $0 }))
                .keyboardShortcut(";", modifiers: [.command, .option])
                .disabled(s == nil)
            Button("Clear Guides") { s?.clearGuides() }.disabled(s?.availability.clearGuides != nil)
            Menu("Show") {
                Toggle("Smart Guides", isOn: snapBinding(\.showsSmartGuides))
            }
            Button("Grid & Guides…") { GridGuidesPreferencesWindow.show() }
            Divider()
            Toggle("Snap", isOn: snapBinding(\.isEnabled))
                .keyboardShortcut(";", modifiers: [.command, .shift])
            Menu("Snap To") {
                Toggle("Guides", isOn: snapBinding(\.toGuides))
                Toggle("Layers", isOn: snapBinding(\.toLayers))
                Toggle("Document Bounds", isOn: snapBinding(\.toDocumentBounds))
                Divider()
                Button("All") { setSnapTargets(true) }
                Button("None") { setSnapTargets(false) }
            }
            Divider()
            Button(PerformanceHUDSettings.shared.isVisible ? "Hide Performance HUD" : "Show Performance HUD") {
                PerformanceHUDSettings.shared.isVisible.toggle()
            }
            Button("Show Tab Bar") { NSApp.keyWindow?.toggleTabBar(nil) }.disabled(s == nil)
            Button("Enter Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }.disabled(s == nil)
        }
    }
}

extension ViewCommands {
    /// App-wide snapping settings (they apply to every window, so they stay enabled without a document).
    private func snapBinding(_ kp: WritableKeyPath<SnapSettings, Bool>) -> Binding<Bool> {
        Binding(get: { SnapPreferences.shared.settings[keyPath: kp] }, set: { SnapPreferences.shared.settings[keyPath: kp] = $0 })
    }

    private func setSnapTargets(_ on: Bool) {
        var s = SnapPreferences.shared.settings
        s.toGuides = on; s.toLayers = on; s.toDocumentBounds = on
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
            Button(s?.panelsHidden == true ? "Show Panels" : "Hide Panels") { s?.panelsHidden.toggle() }
                .disabled(s == nil)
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
