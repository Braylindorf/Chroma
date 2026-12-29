import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import Observation
import SwiftUI
import Testing

/// The menu bar as a person meets it: `ChromaCommands` in a running SwiftUI app, read from `NSApp.mainMenu` after
/// the refresh a shortcut gets. SwiftUI builds command menus only for an app it launched, so each test runs one
/// in a child process (an exit test) with no Dock icon, no focus and nothing on screen.
@Suite(.serialized) struct MenuBarTests {
    @Test func updatingEffectsAndFillsFollowsTheDrawingMarks() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument(), title = "Update Effects and Fills"
                await bar.expect("a new document needs no update") {
                    bar.item("Layer", title)?.toolTip == "No effects or fills need updating."
                }
                #expect(!bar.isEnabled("Layer", title))
                s.perform("Add Overlay") { doc in
                    doc.layers[0].style = LayerStyle()
                    doc.layers[0].style?.colorOverlay = ColorOverlayEffect()
                    doc.layers[0].style?.usesCoverageDrawing = nil
                }
                await bar.expect("an earlier overlay enables the update") { bar.isEnabled("Layer", title) }
                #expect(bar.item("Layer", title)?.toolTip == "The picture may change. Earlier versions of Chroma may not open the saved file.")
                bar.choose("Layer", title)
                await bar.expect("the update turns off its own command") { !bar.isEnabled("Layer", title) }
                #expect(s.history.undoName == title)
                s.undo()
                await bar.expect("Undo restores the earlier drawing") { bar.isEnabled("Layer", title) }
            }
        }
    }

    @Test func projectiveTransformMenuAcceptsShapesAndExplainsTypeLayers() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 12, y: 10, width: 20, height: 24))
                let vector = Layer(name: "Ellipse", content: .shape(shape, rendered: RasterContent()))
                let text = TextContent(string: "Hello", fontSize: 16, origin: CGPoint(x: 12, y: 16))
                let type = Layer(name: "Headline", content: .text(text, rendered: RasterContent()))
                let group = Layer.group("Mixed", children: [type])
                s.perform("Add layers") { doc in
                    doc.layers.append(contentsOf: [vector, group])
                    doc.setActiveLayer(vector.id)
                }
                await bar.expect("the shape accepts both projective modes") {
                    bar.isEnabled("Edit", "Transform", "Perspective") && bar.isEnabled("Edit", "Transform", "Distort")
                }
                s.selectLayer(group.id)
                await bar.expect("the group needs its type layer converted") {
                    ["Perspective", "Distort"].allSatisfy { mode in
                        let item = bar.item("Edit", "Transform", mode)
                        return item?.isEnabled == false
                            && item?.toolTip == "Convert “Headline” to a shape or rasterize it to use perspective."
                    }
                }
            }
        }
    }

    @Test func canvasAidCommandsUseTheirOwnShortcutsAndAvailability() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                #expect(bar.item("View", "New Guide…")?.toolTip == "Open a document first.")
                let s = bar.openDocument()
                await bar.expect("New Guide is enabled") { bar.isEnabled("View", "New Guide…") }
                #expect(bar.item("View", "Extras")?.keyEquivalent == "h")
                #expect(bar.item("View", "Extras")?.keyEquivalentModifierMask == .command)
                let appMenu = NSApp.mainMenu?.items.first?.submenu
                #expect(appMenu?.item(withTitle: "Hide Chroma")?.keyEquivalent == "h")
                #expect(appMenu?.item(withTitle: "Hide Chroma")?.keyEquivalentModifierMask == [.command, .control])
                #expect(appMenu?.item(withTitle: "Hide Others")?.keyEquivalentModifierMask == [.command, .option])
                #expect(appMenu?.item(withTitle: "Show All") != nil)
                bar.choose("View", "Extras")
                #expect(!s.showExtras)
                await bar.pass()
                bar.choose("View", "Extras")
                #expect(s.showExtras)
                for title in ["Slices", "Color Samplers", "Artboard Outlines"] {
                    #expect(bar.isEnabled("View", "Show", title))
                }
                #expect(bar.isEnabled("View", "Snap To", "Grid"))
                s.guidesLocked = true
                await bar.expect("locked guides prevent creating another") {
                    bar.item("View", "New Guide…")?.toolTip == "Guides are locked."
                        && !bar.isEnabled("View", "New Guide…")
                }
            }
        }
    }

    /// AppKit posts a shortcut's change while it holds a lock that changing a shortcut takes. Changing one from there
    /// froze the app at the next ⌘ key, such as ⌘Q.
    @Test func aShortcutChangedBySomethingElseLeavesTheAppRunning() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                // A frozen main thread can't report itself.
                Thread.detachNewThread { sleep(30); exit(EXIT_FAILURE) }
                MainMenu.install()
                _ = bar.openDocument()
                await bar.pass(3)
                for _ in 0..<3 {
                    bar.item("Window", "Minimize")?.keyEquivalentModifierMask = .command
                    MenuRefresher.refreshNow()
                    // The refresh comes just before the key is matched, so Curves has ⌘M by then.
                    #expect(bar.item("Window", "Minimize")?.keyEquivalentModifierMask == [.command, .control])
                    #expect(bar.item("Image", "Adjustments", "Curves…")?.keyEquivalentModifierMask == .command)
                    // With no refresh it still comes back on its own.
                    bar.item("Window", "Minimize")?.keyEquivalentModifierMask = .command
                    await bar.expect("Minimize gets its own shortcut back") {
                        bar.item("Window", "Minimize")?.keyEquivalentModifierMask == [.command, .control]
                    }
                }
            }
        }
    }

    @Test func withoutADocumentOnlyAppWideItemsAreEnabled() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                await bar.expectOnlyAppWideItems("no document")
                #expect(bar.item("File", "Export", "Export Slices…")?.toolTip == "Open a document to export.")
                #expect(bar.item("Edit", "Assign Profile…")?.toolTip == "Open a document first.")
            }
        }
    }

    @Test func aDialogOnTheDocumentLeavesOnlyAppWideItemsEnabled() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                await bar.expect("the document's items are enabled") { bar.isEnabled("Image", "Image Size…") }
                s.activeDialog = .imageSize
                await bar.expectOnlyAppWideItems("a dialog is open", besides: ["File ▸ Close All"])
                s.activeDialog = nil
                await bar.expect("closing the dialog brings the items back") {
                    bar.isEnabled("Image", "Image Size…") && bar.isEnabled("Edit", "Fill…") && bar.isEnabled("Layer", "Duplicate Layer")
                }
            }
        }
    }

    @Test func aDocumentEnablesWhatAppliesAndKeepsTheReasons() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                let applies = [
                    "File ▸ Save", "File ▸ Export ▸ Export As…", "Edit ▸ Copy", "Edit ▸ Paste", "Edit ▸ Clear", "Edit ▸ Fill…",
                    "Image ▸ Mode ▸ Grayscale",
                    "Image ▸ Adjustments ▸ Levels…", "Image ▸ Duplicate", "Layer ▸ New ▸ Group", "Layer ▸ Duplicate Layer",
                    "Layer ▸ Layer Style ▸ Stroke…", "Layer ▸ Layer Mask ▸ Reveal All", "Layer ▸ Group Layers", "Select ▸ All",
                    "Select ▸ Subject", "Select ▸ Load Selection from Layer", "Filter ▸ Blur ▸ Gaussian Blur…", "View ▸ Zoom In",
                    "View ▸ Pixel Aspect Ratio ▸ Square Pixels", "View ▸ Rulers", "Window ▸ Hide Panels",
                ]
                let reasons = [
                    "Edit ▸ Free Transform": "“Background” is position-locked.",
                    "Edit ▸ Transform ▸ Flip Horizontal": "“Background” is position-locked.",
                    "File ▸ Export ▸ Export Slices…": "Draw slices with the Slice tool first.",
                    "File ▸ Export ▸ Artboards to Files…": "Create a visible artboard first.",
                    "Edit ▸ Cut": "Make a selection first.",
                    "Edit ▸ Stroke…": "Make a selection to stroke.",
                    "Image ▸ Mode ▸ 1 Bit": "RGB Color does not support 1 bit.",
                    "Layer ▸ New ▸ Layer via Cut": "Make a selection first.",
                    "Layer ▸ Delete Layer": "A document needs at least one layer.",
                    "Layer ▸ Layer Mask ▸ Apply": "The layer has no mask.",
                    "Layer ▸ Create Clipping Mask": "There's no layer below to clip to.",
                ]
                await bar.expect("items that apply are enabled") { applies.allSatisfy(bar.enabled.contains) }
                #expect(applies.filter { !bar.enabled.contains($0) } == [])
                for (path, reason) in reasons {
                    let item = bar.item(path)
                    #expect(item?.isEnabled == false, "\(path)")
                    #expect(item?.toolTip == reason, "\(path)")
                }
                #expect(!bar.isEnabled("Select", "Deselect") && !bar.isEnabled("Image", "Crop"))
                s.selectAll()
                await bar.expect("a selection enables the items that need one") {
                    bar.isEnabled("Select", "Deselect") && bar.isEnabled("Image", "Crop") && bar.isEnabled("Edit", "Cut")
                        && bar.isEnabled("Select", "Modify", "Feather…")
                }
                s.addAdjustmentLayer(AdjustmentKind.levels.defaultValue, clipToBelow: false)
                #expect(s.document.activeLayer?.mask != nil)
                s.recordLastFilter(.solarize)
                let paints = ["Edit ▸ Fill…", "Edit ▸ Fill with Pattern", "Edit ▸ Stroke…", "Edit ▸ Clear",
                              "Image ▸ Adjustments ▸ Invert", "Filter ▸ Blur ▸ Gaussian Blur…", "Filter ▸ Last Filter (Solarize)"]
                s.paintTarget = .mask
                await bar.expect("an adjustment layer's mask takes paint") { paints.allSatisfy(bar.enabled.contains) }
                #expect(bar.item("Image ▸ Adjustments ▸ Vibrance…")?.isEnabled == false)
                #expect(bar.item("Image ▸ Adjustments ▸ Vibrance…")?.toolTip == "This command requires color pixels.")
                let mask = s.document.activeLayer?.mask?.revision
                bar.choose("Image", "Adjustments", "Invert")
                #expect(s.document.activeLayer?.mask?.revision != mask && s.history.current.name == "Invert")
                s.paintTarget = .pixels
                await bar.expect("its pixels don't") { !paints.contains(where: bar.enabled.contains) }
                #expect(bar.item("Filter ▸ Blur ▸ Gaussian Blur…")?.toolTip == "“\(s.document.activeLayer?.name ?? "")” isn't a pixel layer. Select a pixel layer.")
            }
        }
    }

    @Test func deselectShortcutFollowsQueuedQuickSelectionStrokes() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = await bar.withPendingSelection(.quickSelection) { _ in
                    #expect(bar.press(2, .maskCommand), "⌘D reaches Deselect")
                }
                #expect(s.history.entries.map(\.name) == ["Open", "Quick Selection", "Quick Selection", "Deselect"])
                #expect(s.document.selection == nil && !s.activeTool.hasPendingState)
                #expect(!bar.isEnabled("Select", "Deselect"))
                #expect(!bar.isEnabled("Select", "Grow") && !bar.isEnabled("Select", "Similar") && !bar.isEnabled("Image", "Crop"))
            }
        }
    }

    @Test func reselectShortcutFollowsPendingWandSubtraction() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = await bar.withPendingSelection(.magicWand) { session in
                    let event = ToolEvent(location: CGPoint(x: 50, y: 100), modifiers: .option)
                    session.activeTool.mouseDown(event, session)
                    session.activeTool.mouseUp(event, session)
                    #expect(session.lastSelection == nil)
                    #expect(bar.press(2, [.maskCommand, .maskShift]), "⇧⌘D reaches Reselect")
                }
                #expect(s.history.entries.map(\.name) == ["Open", "Magic Wand", "Magic Wand", "Reselect"])
                #expect(s.document.selection?.bounds == IntRect(x: 0, y: 0, width: 300, height: 480))
            }
        }
    }

    @Test func reselectShortcutFollowsQueuedStripSubtraction() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = await bar.withPendingSelection(.singleColumnMarquee) { session in
                    let event = ToolEvent(location: CGPoint(x: 50, y: 100), modifiers: .option)
                    session.activeTool.mouseDown(event, session)
                    session.activeTool.mouseUp(event, session)
                    #expect(bar.press(2, [.maskCommand, .maskShift]), "⇧⌘D reaches Reselect")
                }
                #expect(s.history.current.name == "Reselect")
                #expect(s.document.selection?.bounds == IntRect(x: 50, y: 0, width: 1, height: 480))
            }
        }
    }

    @Test func selectionCommandsFollowTheFirstPendingWandClick() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                for command in ["Deselect", "Grow", "Similar", "Crop"] {
                    let s = await bar.withPendingSelection(.magicWand) { session in
                        switch command {
                        case "Deselect": #expect(bar.press(2, .maskCommand), "⌘D reaches Deselect")
                        case "Crop": bar.choose("Image", "Crop")
                        default:
                            session.options.selection.wandTolerance = 255
                            bar.choose("Select", command)
                            session.endPendingToolEdits()
                        }
                    }
                    #expect(s.history.entries.map(\.name) == ["Open", "Magic Wand", command])
                    #expect(!s.activeTool.hasPendingState)
                    switch command {
                    case "Deselect": #expect(s.document.selection == nil && !bar.isEnabled("Select", "Deselect"))
                    case "Crop": #expect(s.document.size == IntSize(width: 300, height: 480))
                    default: #expect(s.document.selection?.bounds == s.document.bounds)
                    }
                }
            }
        }
    }

    @Test func selectionMasksAndDialogsFollowTheFirstPendingWandClick() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                for command in ["Reveal Selection", "Hide Selection", "Select and Mask…", "Options", "Feather…"] {
                    let s = await bar.withPendingSelection(.magicWand) { session in
                        switch command {
                        case "Select and Mask…":
                            #expect(bar.press(15, [.maskAlternate, .maskCommand]), "⌥⌘R reaches Select and Mask")
                        case "Options":
                            let panel = HostedPanel(HStack { SelectAndMaskButton() }.environment(session),
                                                    size: CGSize(width: 240, height: 40))
                            defer { panel.close() }
                            #expect(panel.button("Select and Mask…")?.isEnabled == true)
                            #expect(panel.press("Select and Mask…"))
                        case "Feather…": bar.choose("Select", "Modify", command)
                        default: bar.choose("Layer", "Layer Mask", command)
                        }
                        #expect(!session.activeTool.hasPendingState)
                        #expect(session.document.selection?.bounds == IntRect(x: 0, y: 0, width: 300, height: 480))
                    }
                    switch command {
                    case "Select and Mask…", "Options": #expect(s.activeDialog == .selectAndMask)
                    case "Feather…": #expect(s.activeDialog == .modifySelection(.feather))
                    default:
                        let reveal = command == "Reveal Selection"
                        let mask = s.document.activeLayer?.mask
                        #expect(mask?.buffer[50, 100] == (reveal ? 255 : 0))
                        #expect(mask?.buffer[450, 100] == (reveal ? 0 : 255))
                        #expect(s.history.entries.map(\.name) == ["Open", "Magic Wand", "Add Layer Mask"])
                        s.undo()
                        #expect(s.document.activeLayer?.mask == nil && s.document.selection != nil)
                    }
                    s.activeDialog = nil
                }
            }
        }
    }

    @Test func layerVectorMaskActsOnTheActiveLayer() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                @MainActor func titles() -> [String]? { bar.item("Layer", "Vector Mask")?.submenu?.items.map { $0.isSeparatorItem ? "-" : $0.title } }
                @MainActor func expectRefused(_ items: [String: String], _ when: String) async {
                    await bar.expect("\(when): \(items)") {
                        for (title, reason) in items {
                            let item = bar.item("Layer", "Vector Mask", title)
                            guard item?.isEnabled == false, item?.toolTip == reason else { return false }
                        }
                        return true
                    }
                }
                await bar.expect("the submenu is there") {
                    titles() == ["Reveal All", "Current Path", "-", "Delete", "Rasterize", "-", "Disable", "Unlink"]
                }
                await bar.expect("a bare layer takes a mask") { bar.isEnabled("Layer", "Vector Mask", "Reveal All") }
                let none = "The layer has no vector mask."
                await expectRefused(["Current Path": "Draw or select a path first.", "Delete": none, "Rasterize": none, "Disable": none,
                                     "Unlink": none], "no mask")
                let corners = [CGPoint(x: 4, y: 4), CGPoint(x: 20, y: 4), CGPoint(x: 20, y: 20)].map { PathAnchor($0) }
                s.perform("Path") { $0.editPath(VectorPath(name: "Corner", subpaths: [Subpath(anchors: corners, isClosed: true)])) }
                await bar.expect("a path can become a mask") { bar.isEnabled("Layer", "Vector Mask", "Current Path") }
                @MainActor func mask() -> VectorMask? { s.document.activeLayer?.vectorMask }

                bar.choose("Layer", "Vector Mask", "Current Path")
                #expect(mask()?.path.subpaths.first?.anchors.count == 3 && s.history.current.name == "Add Vector Mask")
                let already = "The layer already has a vector mask."
                await expectRefused(["Reveal All": already, "Current Path": already], "masked")
                bar.choose("Layer", "Vector Mask", "Disable")
                #expect(mask()?.isEnabled == false)
                await bar.expect("the title names the next state") { bar.isEnabled("Layer", "Vector Mask", "Enable") }
                await expectRefused(["Rasterize": "Enable the vector mask to rasterize it."], "off")
                bar.choose("Layer", "Vector Mask", "Enable")
                #expect(mask()?.isEnabled == true)
                bar.choose("Layer", "Vector Mask", "Unlink")
                #expect(mask()?.isLinked == false)
                await bar.expect("and for the link") { bar.isEnabled("Layer", "Vector Mask", "Link") }
                bar.choose("Layer", "Vector Mask", "Link")
                #expect(mask()?.isLinked == true)
                await bar.expect("rasterizing is possible again") { bar.isEnabled("Layer", "Vector Mask", "Rasterize") }
                bar.choose("Layer", "Vector Mask", "Rasterize")
                #expect(mask() == nil && s.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 18, y: 6)) == 255)
                await bar.expect("the layer can take another") { bar.isEnabled("Layer", "Vector Mask", "Reveal All") }
                bar.choose("Layer", "Vector Mask", "Reveal All")
                #expect(mask()?.path.isEmpty == true)
                await bar.expect("and lose it") { bar.isEnabled("Layer", "Vector Mask", "Delete") }
                bar.choose("Layer", "Vector Mask", "Delete")
                #expect(mask() == nil && s.history.current.name == "Delete Vector Mask")
                if let id = s.document.activeLayerID { s.setLocks(id, .pixels) }
                let locked = "Unlock pixels and transparency to edit its vector mask."
                await expectRefused(["Reveal All": locked, "Current Path": locked], "locked")
            }
        }
    }

    @Test func typeBecomesAPathOrAShape() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let path = "Type ▸ Create Work Path", shape = "Type ▸ Convert to Shape"
                @MainActor func refuses(_ item: String, _ reason: String) -> Bool { bar.item(item)?.isEnabled == false && bar.item(item)?.toolTip == reason }
                await bar.expect("nothing to convert without a document") {
                    refuses(path, "Open a document first.") && refuses(shape, "Open a document first.")
                }
                let s = bar.openDocument()
                await bar.expect("a pixel layer has no letters") { refuses(path, "Select one text layer.") && refuses(shape, "Select one text layer.") }

                @MainActor func content(_ string: String) -> LayerContent {
                    let text = TextContent(string: string, fontSize: 20)
                    return .text(text, rendered: TextRenderer.render(text, colorSpace: s.document.colorSpace, format: .rgba8))
                }
                let layer = Layer(name: "Type", content: content("Hi👍"))
                s.addLayer(layer, name: "Add")
                let emoji = "“👍” has no outline to convert."
                await bar.expect("an emoji stands in the way") { refuses(path, emoji) && refuses(shape, emoji) }
                let letters = content("Hi")
                s.perform("Edit") { $0.updateLayer(layer.id) { $0.content = letters } }
                await bar.expect("letters convert") { bar.isEnabled(path) && bar.isEnabled(shape) }
                bar.choose("Type", "Create Work Path")
                #expect(s.history.current.name == "Create Work Path" && s.document.activePath?.isEmpty == false)
                await bar.pass()
                bar.choose("Type", "Convert to Shape")
                #expect(s.history.current.name == "Convert to Shape" && s.document.layer(layer.id)?.kind == .shape)
                await bar.expect("a shape has no letters") { refuses(path, "Select one text layer.") && refuses(shape, "Select one text layer.") }

                // Typing doesn't update the menu, so it offers both for the letters to come.
                s.options.vector.autoFontSize = false
                s.options.vector.fontSize = 20
                let editor = bar.openTypeEditor(s)
                await bar.expect("type being edited converts") { bar.isEnabled(path) && bar.isEnabled(shape) }
                editor.insert("A")
                bar.choose("Type", "Convert to Shape")
                #expect(s.textEditingLayerID == nil && s.document.activeLayer?.kind == .shape && s.history.current.name == "Convert to Shape")
            }
        }
    }

    // MARK: Text editing

    @Test(arguments: TextScene.allCases) func textEditingItemsActOnTheFocusedField(_ scene: TextScene) async {
        await #expect(processExitsWith: .success) { [scene = scene as TextScene] in
            await MenuBarApp.run { bar in
                let s = scene == .noDocument ? nil : bar.openDocument()
                if let s {
                    s.selectAll()
                    s.newLayer()   // Undo would name this step
                    await bar.expect("Undo names the step") { bar.title("Edit", key: "z") == "Undo New Layer" }
                    s.deselect()   // Cut on the document needs a selection
                    if scene == .dialog { s.activeDialog = .imageSize }
                }
                let history = s?.history.currentIndex
                let text = RecordingTextView()
                bar.focus(text)
                let items = [("Edit", "Undo", "undo"), ("Edit", "Redo", "redo"), ("Edit", "Cut", "cut"),
                             ("Edit", "Copy", "copy"), ("Edit", "Paste", "paste"), ("Select", "All", "selectAll")]
                let available = { items.filter { bar.isEnabled($0.0, $0.1) }.map(\.1) }
                await bar.wait { available().count == items.count }
                #expect(available() == items.map(\.1), "\(scene): enabled, under their own names, while a field has focus")
                for (menu, title, action) in items where bar.isEnabled(menu, title) {
                    text.actions = []
                    bar.choose(menu, title)
                    #expect(text.actions == [action], "\(scene): \(title) acts on the text")
                }
                #expect(s?.history.currentIndex == history, "\(scene): the document is untouched")

                bar.focus(nil)
                if scene == .document {
                    await bar.expect("leaving the field gives the items back to the document") {
                        !bar.isEnabled("Edit", "Cut") && bar.isEnabled("Edit", "Copy") && bar.title("Edit", key: "z") == "Undo Deselect"
                    }
                } else {
                    await bar.expect("\(scene): leaving the field disables them") { available().isEmpty }
                }
            }
        }
    }

    enum TextScene: String, CaseIterable, Codable, Sendable { case noDocument, document, dialog }

    /// The inline type editor is the app's own view, not an AppKit text view, and the menus treat it as text all the same.
    @Test func textEditingItemsActOnTheInlineTypeEditor() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                s.newLayer()
                s.selectAll()
                await bar.expect("Undo names the step") { bar.title("Edit", key: "z") == "Undo Select All" }
                let selection = s.document.selection?.revision, history = s.history.currentIndex
                let editor = bar.openTypeEditor(s)
                let string = { editor.text.string }
                let state = { ["Undo", "Redo", "Cut", "Copy", "Paste"].filter { bar.isEnabled("Edit", $0) } }

                Clipboard.current.clearContents()
                await bar.expect("with nothing typed, selected or copied, only Select ▸ All is left") {
                    state() == [] && bar.isEnabled("Select", "All")
                }
                #expect(bar.item("Edit", "Cut")?.toolTip == "Select some text first.")
                #expect(bar.item("Edit", "Copy")?.toolTip == "Select some text first.")
                #expect(bar.item("Edit", "Paste")?.toolTip == "The clipboard has no text.")
                Clipboard.current.setData(Data([1]), forType: .png)
                await bar.pass(2)
                #expect(state() == [], "an image on the clipboard is not for the text")

                editor.insert("Hi")
                await bar.expect("typing can be undone") { state() == ["Undo"] }
                #expect(bar.title("Edit", key: "z") == "Undo")
                bar.choose("Select", "All")
                #expect(editor.selection == NSRange(location: 0, length: 2), "All selects the text")
                await bar.expect("selected text can be cut and copied") { state() == ["Undo", "Cut", "Copy"] }
                bar.choose("Edit", "Copy")
                #expect(Clipboard.current.string(forType: .string) == "Hi")
                await bar.expect("copied text can be pasted") { state() == ["Undo", "Cut", "Copy", "Paste"] }
                bar.choose("Edit", "Cut")
                #expect(string() == "")
                await bar.expect("the selection is gone") { state() == ["Undo", "Paste"] }
                bar.choose("Edit", "Paste")
                #expect(string() == "Hi")
                await bar.pass(2)

                for expected in ["", "Hi", ""] {
                    await bar.expect("there is an edit to undo") { bar.isEnabled("Edit", "Undo") }
                    bar.choose("Edit", "Undo")
                    #expect(string() == expected)
                }
                await bar.expect("only redo is left, under its own name") { state() == ["Redo", "Paste"] && bar.item("Edit", "Redo") != nil }
                bar.choose("Edit", "Redo")
                #expect(string() == "Hi")
                editor.view.undo(nil)
                editor.view.undo(nil)   // one past the first edit

                #expect(s.textEditingLayerID == editor.layerID, "still editing")
                #expect(s.history.currentIndex == history && s.document.selection?.revision == selection, "the document is untouched")
                s.endTextEditing(commit: false)
                bar.focus(nil)
                await bar.expect("the items go back to the document") { bar.title("Edit", key: "z") == "Undo Select All" && bar.isEnabled("Edit", "Cut") }
            }
        }
    }

    @Test func textShortcutsReachTheInlineTypeEditor() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                TextEditingKeys.install()
                let s = bar.openDocument()
                s.newLayer()
                let history = s.history.currentIndex, editor = bar.openTypeEditor(s)
                editor.insert("Hi")
                await bar.pass(2)
                let a: CGKeyCode = 0, z: CGKeyCode = 6, x: CGKeyCode = 7, c: CGKeyCode = 8, v: CGKeyCode = 9
                bar.send(a, .maskCommand)
                #expect(editor.selection.length == 2 && s.document.selection == nil, "⌘A")
                bar.send(c, .maskCommand)
                #expect(Clipboard.current.string(forType: .string) == "Hi", "⌘C")
                bar.send(x, .maskCommand)
                #expect(editor.text.string == "", "⌘X")
                bar.send(v, .maskCommand)
                bar.send(v, .maskCommand)
                #expect(editor.text.string == "HiHi", "⌘V")
                bar.send(z, .maskCommand)
                #expect(editor.text.string == "Hi", "⌘Z")
                bar.send(z, [.maskCommand, .maskShift])
                #expect(editor.text.string == "HiHi", "⇧⌘Z")
                for _ in 0..<6 { bar.send(z, .maskCommand) }
                #expect(editor.text.string == "" && s.textEditingLayerID == editor.layerID, "⌘Z stops at the first edit")
                #expect(s.history.currentIndex == history)
            }
        }
    }

    @Test func inlineTypeEditorHasAContextMenu() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument(), editor = bar.openTypeEditor(s), view = editor.view
                editor.insert("Hello there")
                Clipboard.current.clearContents()
                var open: NSMenu?
                /// The menu a right-click at the caret position `index` opens.
                @MainActor func menu(at index: Int, nudge: CGFloat = 0) -> [String: NSMenuItem] {
                    let (top, bottom) = editor.layout.caret(at: index)
                    let p = CGPoint(x: (top.x + bottom.x) / 2 + nudge, y: (top.y + bottom.y) / 2).applying(view.localToView)
                    guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(p, to: nil), modifierFlags: [], timestamp: 0,
                                                     windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                          let menu = view.menu(for: e) else { return [:] }
                    open = menu
                    menu.update()
                    let items = menu.items.filter { !$0.isSeparatorItem }
                    #expect(items.map(\.title) == ["Cut", "Copy", "Paste", "Select All"])
                    #expect(!menu.allowsContextMenuPlugIns)
                    return Dictionary(uniqueKeysWithValues: items.map { ($0.title, $0) })
                }
                @MainActor func enabled(_ items: [String: NSMenuItem]) -> [String] { items.values.filter(\.isEnabled).map(\.title).sorted() }
                @MainActor func choose(_ item: NSMenuItem?) {
                    guard let item, let menu = item.menu else { Issue.record("no item"); return }
                    menu.performActionForItem(at: menu.index(of: item))
                }

                defer { withExtendedLifetime(open) {} }
                var items = menu(at: 3)
                #expect(editor.selection == NSRange(location: 3, length: 0), "the caret goes where the click was")
                #expect(enabled(items) == ["Select All"])
                #expect(items["Copy"]?.toolTip == "Select some text first." && items["Paste"]?.toolTip == "The clipboard has no text.")
                editor.select(NSRange(location: 0, length: 5))
                items = menu(at: 2)
                #expect(editor.selection == NSRange(location: 0, length: 5), "a click on the selection keeps it")
                #expect(enabled(items) == ["Copy", "Cut", "Select All"])
                choose(items["Cut"])
                #expect(editor.text.string == " there" && Clipboard.current.string(forType: .string) == "Hello")
                items = menu(at: 6)
                #expect(enabled(items) == ["Paste", "Select All"])
                choose(items["Paste"])
                #expect(editor.text.string == " thereHello")
                choose(items["Select All"])
                #expect(editor.selection.length == 11)
                items = menu(at: 11, nudge: 3)
                #expect(editor.selection == NSRange(location: 11, length: 0), "a click beside the selection moves the caret")
            }
        }
    }

    /// Bug: SwiftUI can't see a tool's pending state, so ⌘Z stayed disabled for an unfinished edit in a new document.
    @Test func undoCancelsAnUnfinishedEditInADocumentWithNoHistory() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                AppModel.shared.activeToolID = .polygonalLasso
                let s = bar.openDocument()
                await bar.expect("the document arrives") { bar.isEnabled("Image", "Image Size…") }
                await bar.pass(3)
                #expect(!bar.isEnabled("Edit", "Undo"), "nothing to undo yet")
                let p = CGPoint(x: 4, y: 4), tool = s.activeTool
                tool.mouseDown(ToolEvent(location: p, viewLocation: p), s)
                tool.mouseUp(ToolEvent(location: p, viewLocation: p), s)
                #expect(tool.hasPendingState)
                await bar.expect("Undo can cancel the lasso") { bar.isEnabled("Edit", "Undo") }
                #expect(bar.press(6, .maskCommand) && !tool.hasPendingState, "⌘Z cancels it")
                await bar.expect("and then there is nothing to undo") { !bar.isEnabled("Edit", "Undo") }
            }
        }
    }

    // MARK: Titles

    @Test func tabBarAndFullScreenTitlesSayWhatTheyWillDo() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                let window = DocumentWindow(), second = DocumentWindow()
                SessionWindows.shared.register(window, for: s)
                await bar.expect("full screen is offered") { bar.isEnabled("View", "Enter Full Screen") && bar.isEnabled("View", "Show Tab Bar") }

                let before = MenuState(.shared)
                window.fullScreen = true
                NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
                await bar.expect("a full-screen window offers the way out") {
                    bar.isEnabled("View", "Exit Full Screen") && bar.item("View", "Enter Full Screen") == nil
                }
                #expect(MenuState(.shared) != before, "a shortcut would refresh the menus")
                bar.choose("View", "Exit Full Screen")
                #expect(window.toggles == 1, "the item acts on the document's window, whichever window is key")
                window.fullScreen = false
                NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
                await bar.expect("back to Enter") { bar.isEnabled("View", "Enter Full Screen") && bar.item("View", "Exit Full Screen") == nil }

                window.orderFrontRegardless()
                bar.choose("View", "Show Tab Bar")
                #expect(window.tabGroup?.isTabBarVisible == true)
                await bar.expect("a visible tab bar can be hidden") {
                    bar.isEnabled("View", "Hide Tab Bar") && bar.item("View", "Show Tab Bar") == nil
                }
                bar.choose("View", "Hide Tab Bar")
                #expect(window.tabGroup?.isTabBarVisible != true)
                await bar.expect("back to Show") { bar.isEnabled("View", "Show Tab Bar") && bar.item("View", "Hide Tab Bar") == nil }

                window.addTabbedWindow(second, ordered: .above)
                window.toggleTabBar(nil)
                #expect(window.tabGroup?.isTabBarVisible == true, "AppKit ignores the request, so the item must not offer it")
                await bar.expect("the tab bar can't be hidden while there are several tabs") {
                    bar.item("View", "Hide Tab Bar")?.isEnabled == false
                }
            }
        }
    }

    @Test func anEllipsisMeansTheItemAsksFirst() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                await bar.expect("the document's items are enabled") { bar.isEnabled("Layer", "New", "Group") }
                #expect(bar.item("File", "Export", "Quick Export as PNG…") != nil, "it asks where to save")
                let adjustments = AdjustmentKind.allCases.filter(\.supportsLayer).map { "Layer ▸ New Adjustment Layer ▸ \($0.displayName)" }
                #expect(adjustments.count > 10)
                let actAtOnce = ["Layer ▸ New ▸ Layer", "Layer ▸ New Fill Layer ▸ Solid Color", "Layer ▸ New Fill Layer ▸ Gradient",
                                "Layer ▸ New Fill Layer ▸ Pattern"] + adjustments
                #expect(actAtOnce.filter { bar.item($0) == nil } == [], "these add a layer without asking, so they have no ellipsis")
                for path in actAtOnce where bar.item(path) != nil {
                    let layers = s.document.allLayers.count
                    bar.choose(path)
                    #expect(s.document.allLayers.count == layers + 1 && s.activeDialog == nil, "\(path) adds its layer at once")
                }
                for kind in AdjustmentKind.menuSections.joined() {
                    #expect(bar.item("Image", "Adjustments", kind.displayName + (kind.isParameterless ? "" : "…")) != nil)
                }
            }
        }
    }

    // MARK: Shortcuts, colors and cost

    /// No test chooses either item: both open a system panel.
    @Test func printAndPageSetupFollowTheDocument() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let titles = ["Page Setup…", "Print…"]
                for title in titles {
                    #expect(bar.item("File", title)?.isEnabled == false, "\(title) needs a document")
                    #expect(bar.item("File", title)?.toolTip == "Open a document to print.", "\(title)")
                }
                let s = bar.openDocument()
                await bar.expect("the document can be printed") { titles.allSatisfy { bar.isEnabled("File", $0) } }
                #expect(bar.item("File", "Print…")?.keyEquivalent == "p")
                #expect(bar.item("File", "Print…")?.keyEquivalentModifierMask == .command)
                #expect(bar.item("File", "Page Setup…")?.keyEquivalent.lowercased() == "p")
                #expect(bar.item("File", "Page Setup…")?.keyEquivalentModifierMask.contains([.command, .shift]) == true)
                let file = NSApp.mainMenu?.item(withTitle: "File")?.submenu?.items.map(\.title) ?? []
                if let setup = file.firstIndex(of: titles[0]), let export = file.firstIndex(of: "Export") {
                    #expect(file.firstIndex(of: titles[1]) == setup + 1 && export < setup, "Page Setup and Print close the File menu")
                } else { Issue.record("File has no Page Setup or Export: \(file)") }
                let listed = ShortcutCatalog.menuItems(in: NSApp.mainMenu)
                #expect(listed.contains { $0.section == "File" && $0.name == "Print" && $0.keys == "⌘P" })
                #expect(listed.contains { $0.section == "File" && $0.name == "Page Setup" && $0.keys == "⇧⌘P" })

                let before = MenuState(.shared)
                s.isConvertingMode = true
                await bar.expect("a conversion holds printing back") { !titles.contains { bar.isEnabled("File", $0) } }
                #expect(MenuState(.shared) != before, "a shortcut would refresh the menus")
                #expect(bar.item("File", "Print…")?.toolTip == "Wait for the running conversion to finish.")
                s.isConvertingMode = false
                await bar.expect("the items come back") { titles.allSatisfy { bar.isEnabled("File", $0) } }
            }
        }
    }

    /// Read as a person reads it: the shortcut the menu shows has to be found in the dialog under the item's name.
    @Test func theShortcutsDialogListsWhatTheMenusShow() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                _ = bar.openDocument()
                await bar.expect("the document arrives") { bar.isEnabled("Image", "Image Size…") }
                let dialog = HostedPanel(KeyboardShortcutsDialog(), size: CGSize(width: 460, height: 520), hasKeyboard: true)
                for (path, name, keys) in [(["View", "Rulers"], "Rulers", "Command R"), (["View", "Grid"], "Grid", "Command Apostrophe"),
                                           (["View", "Guides"], "Guides", "Command Semicolon"), (["File", "Close All"], "Close All", "Option Command W"),
                                           (["Select", "Reselect"], "Reselect", "Shift Command D"),
                                           (["Filter", "Last Filter"], "Last Filter", "Control Command F")] {
                    #expect(bar.item(path.joined(separator: " ▸ "))?.keyEquivalent.isEmpty == false, "\(name) has a shortcut in its menu")
                    #expect(dialog.type(name, into: "Search shortcuts"))
                    #expect(dialog.wait { dialog.shows("\(name), \(keys)") }, "\(name) is listed with \(keys), not: \(dialog.elements.filter { $0.role == .staticText }.map { $0.label + $0.value })")
                }
                dialog.close()
            }
        }
    }

    @Test func theShortcutsListIsTheMenuBar() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                MenuShortcutAudit.run("no document")
                let s = bar.openDocument()
                await bar.expect("the document arrives") { bar.isEnabled("Image", "Image Size…") }
                s.newLayer()
                s.newLayer()
                s.recordLastFilter(.solarize)
                if let id = s.document.activeLayerID { s.toggleClippingMask(id) }
                await bar.expect("titles say what they would do") {
                    bar.title("Edit", key: "z")?.hasPrefix("Undo ") == true && bar.item("Layer", "Release Clipping Mask") != nil
                        && bar.item("Filter", "Last Filter (Solarize)") != nil
                }
                MenuShortcutAudit.run("a document")
                let names = MenuShortcutAudit.list.map { "\($0.section): \($0.name)" }
                for name in ["Edit: Undo", "Edit: Redo", "Edit: Transform ▸ Again", "Filter: Last Filter", "Layer: Create or Release Clipping Mask",
                             "Layer: New ▸ Layer", "Layer: Bring Forward", "Image: Adjustments ▸ Levels", "View: Rulers", "Chroma: Hide Chroma"] {
                    #expect(names.filter { $0 == name }.count == 1, "\(name) in \(names)")
                }
            }
        }
    }

    @Test func openingTheShortcutsDialogLeavesTheMenusAlone() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                s.newLayer()
                await bar.expect("the document arrives") { bar.title("Edit", key: "z") == "Undo New Layer" }
                await bar.pass(3)
                let before = MenuShortcutAudit.everything, refreshes = MenuRefresher.refreshCount, step = s.history.currentIndex
                let dialog = HostedPanel(KeyboardShortcutsDialog(), size: CGSize(width: 460, height: 520), hasKeyboard: true)
                #expect(dialog.type("⌘R", into: "Search shortcuts"))
                #expect(dialog.wait { dialog.shows("Rulers, Command R") })
                #expect(MenuShortcutAudit.everything == before && MenuRefresher.refreshCount == refreshes)
                #expect(s.history.currentIndex == step && s.activeDialog == nil && !s.showRulers && AppModel.shared.sessions.count == 1)
                dialog.close()
            }
        }
    }

    @Test func transformCommandsAppearInTheEditMenu() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let session = bar.openDocument()
                await bar.expect("a locked background cannot be transformed") {
                    bar.item("Edit", "Free Transform")?.isEnabled == false
                }
                session.performImmediately("Unlock Background") { doc in
                    if let id = doc.activeLayerID { doc.updateLayer(id) { $0.locks = [] } }
                }
                await bar.expect("the unlocked layer can be transformed") { bar.isEnabled("Edit", "Free Transform") }
                for title in ["Scale", "Rotate", "Skew", "Distort", "Perspective",
                              "Rotate 180°", "Rotate 90° Clockwise", "Rotate 90° Counter Clockwise"] {
                    #expect(bar.isEnabled("Edit", "Transform", title), "\(title) can act on the active layer")
                }
                let again = bar.item("Edit", "Transform", "Again")
                #expect(again != nil)
                #expect(again?.isEnabled == false)
                #expect(again?.keyEquivalent.lowercased() == "t")
                #expect(again?.keyEquivalentModifierMask.contains([.shift, .command]) == true)
                #expect(again?.toolTip == "Apply a transform first.")
                bar.choose("Edit", "Transform", "Rotate 90° Clockwise")
                await bar.expect("Again is enabled after a committed turn") {
                    bar.isEnabled("Edit", "Transform", "Again")
                }
                #expect(bar.press(17, [.maskCommand, .maskShift]))
                #expect(session.history.current.name == "Transform Again")
            }
        }
    }

    /// Their titles, their reasons and what they act on follow the tool, the path and what is selected of it.
    @Test func transformCommandsTakeThePathUnderAPathTool() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument()
                let square = Subpath(anchors: [(4, 4), (14, 4), (14, 12), (4, 12)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
                let locked = "“Background” is position-locked."
                await bar.expect("the layer is locked") { bar.item("Edit", "Free Transform")?.toolTip == locked }
                s.setActiveTool(.pathSelection)
                await bar.pass(3)
                #expect(bar.item("Edit", "Free Transform")?.toolTip == locked, "there is no path to take")
                s.perform("Path") { $0.editPath(VectorPath(name: "Work Path", subpaths: [square])) }
                await bar.expect("the commands take the path") { bar.isEnabled("Edit", "Free Transform Path") }
                #expect(bar.item("Edit", "Free Transform") == nil && bar.item("Edit", "Transform") == nil)
                for title in ["Scale", "Rotate", "Skew", "Distort", "Perspective", "Rotate 180°", "Rotate 90° Clockwise",
                              "Rotate 90° Counter Clockwise", "Flip Horizontal", "Flip Vertical"] {
                    #expect(bar.isEnabled("Edit", "Transform Path", title), "\(title)")
                }
                #expect(bar.item("Edit", "Transform Path", "Again")?.toolTip == "Apply a transform first.")

                bar.choose("Edit", "Transform Path", "Rotate 90° Clockwise")
                let turned = [(13, 3), (13, 13), (5, 13), (5, 3)].map { CGPoint(x: $0.0, y: $0.1) }
                #expect(s.history.current.name == "Rotate 90° Clockwise" && s.document.activePath?.subpaths.first?.anchors.map(\.point) == turned)
                await bar.expect("Again repeats it") { bar.isEnabled("Edit", "Transform Path", "Again") }
                #expect(bar.press(17, [.maskCommand, .maskShift]))
                #expect(s.history.current.name == "Transform Again" && s.activeToolID == .pathSelection)
                #expect(bar.press(17, .maskCommand))
                #expect(s.isFreeTransforming && s.activeToolID == .pathSelection)
                s.activeTool.cancelPending(s)

                s.setActiveTool(.directSelection)
                let corner = s.document.activePath?.subpaths.first?.anchors.first?.point ?? .zero
                s.activeTool.mouseDown(ToolEvent(location: corner, viewLocation: corner), s)
                s.activeTool.mouseUp(ToolEvent(location: corner, viewLocation: corner), s)
                await bar.expect("one anchor is Points") { bar.isEnabled("Edit", "Free Transform Points") }
                for title in ["Distort", "Perspective"] {
                    let item = bar.item("Edit", "Transform Points", title)
                    #expect(item?.isEnabled == false && item?.toolTip == "Perspective and Distort need whole contours. Select all their anchors.", "\(title)")
                }
                #expect(bar.isEnabled("Edit", "Transform Points", "Skew"))

                s.setActiveTool(.move)
                await bar.expect("the Move tool is for layers") { bar.item("Edit", "Free Transform")?.toolTip == locked }
                #expect(bar.item("Edit", "Transform", "Skew")?.isEnabled == false)
                s.setActiveTool(.pathSelection)
                await bar.expect("back to the path") { bar.isEnabled("Edit", "Free Transform Path") }
                s.undo(); s.undo(); s.undo()
                await bar.expect("undoing the path leaves the layer") { bar.item("Edit", "Free Transform")?.toolTip == locked }
                s.redo()
                await bar.expect("and redoing brings the path back") { bar.isEnabled("Edit", "Free Transform Path") }
                let path = s.document.activePath?.id
                s.selectPath(nil)
                await bar.expect("a path that isn't selected isn't taken") { bar.item("Edit", "Free Transform")?.toolTip == locked }
                s.selectPath(path)
                let other = bar.openDocument()
                await bar.expect("another document has no path") { bar.item("Edit", "Free Transform")?.toolTip == locked }
                AppModel.shared.activeSession = s
                await bar.expect("this one still does") { bar.isEnabled("Edit", "Free Transform Path") }
                #expect(other.history.entries.count == 1)
            }
        }
    }

    @Test func shortcutsFollowTheDocumentAndItsDialogs() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let n: CGKeyCode = 45, e: CGKeyCode = 14
                #expect(!bar.press(n, [.maskCommand, .maskShift]), "⇧⌘N has no document to act on")
                let s = bar.openDocument()
                let layers = { s.document.allLayers.count }, ready = { bar.isEnabled("Image", "Image Size…") }
                await bar.expect("the document arrives", ready)
                #expect(bar.press(n, [.maskCommand, .maskShift]) && layers() == 2)
                await bar.expect("there is a layer to merge") { bar.isEnabled("Layer", "Merge Down") }
                s.activeDialog = .imageSize
                await bar.expect("the dialog arrives") { !ready() }
                #expect(!bar.press(n, [.maskCommand, .maskShift]), "⇧⌘N while a dialog is open")
                #expect(!bar.press(e, .maskCommand), "⌘E while a dialog is open")
                #expect(layers() == 2)
                s.activeDialog = nil
                await bar.expect("the dialog closes", ready)
                #expect(bar.press(e, .maskCommand) && layers() == 1, "⌘E merges again")
            }
        }
    }

    @Test func nativeClipboardMenusShareLayerAndMaskReasons() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                guard let profile = try? CMYKProfile.generic() else {
                    Issue.record("Missing the generic ink profile")
                    return
                }
                let doc = Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk16,
                                   profile: profile, background: .black(.cmyk16))
                let s = AppModel.shared.adopt(doc, name: "Ink clipboard menus")
                AppModel.shared.activeSession = s
                await bar.expect("native clipboard commands are enabled on a position-locked layer") {
                    ["Copy", "Cut", "Copy Merged", "Paste", "Clear"].allSatisfy { bar.isEnabled("Edit", $0) }
                        && bar.isEnabled("Layer", "New", "Layer via Copy")
                        && bar.isEnabled("Layer", "New", "Layer via Cut")
                }
                guard let layer = doc.activeLayerID else { return }
                s.setLocks(layer, [.transparency])
                await bar.expect("removing ink obeys the transparency lock") {
                    bar.item("Edit", "Cut")?.toolTip == "Transparency is locked."
                        && bar.item("Edit", "Clear")?.toolTip == "Transparency is locked."
                        && bar.item("Layer", "New", "Layer via Cut")?.toolTip == "Transparency is locked."
                        && bar.isEnabled("Edit", "Copy")
                }
                s.setLocks(layer, [])
                s.setVisibility(layer, false)
                await bar.expect("hidden plates can only be read through the visible composite") {
                    bar.item("Edit", "Copy")?.toolTip == "The layer is hidden."
                        && bar.isEnabled("Edit", "Copy Merged")
                }
                s.setVisibility(layer, true)
                s.addMask(layer, .revealAll)
                s.paintTarget = .mask
                await bar.expect("mask-target clipboard refusal") {
                    bar.item("Edit", "Copy")?.toolTip == "Select the layer’s pixels to edit its CMYK plates."
                        && bar.item("Edit", "Paste")?.toolTip == "Select the layer’s pixels to paste into this CMYK document."
                }
            }
        }
    }

    /// The menu hands over `session.foregroundColor` and the Layers panel's button a gray-encoded interface color.
    @Test func nativeInkLayerCommandsReachTheActiveDocument() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                for format in CMYKFormat.allCases {
                    guard let profile = try? CMYKProfile.generic() else {
                        Issue.record("Missing the generic ink profile")
                        return
                    }
                    let doc = Document(size: IntSize(width: 32, height: 32), inkFormat: format, profile: profile)
                    let s = AppModel.shared.adopt(doc, name: "Ink menus")
                    AppModel.shared.activeSession = s
                    await bar.expect("a single ink layer can't merge") {
                        bar.item("Layer", "Merge Down")?.toolTip == "There's no layer below to merge into."
                            && bar.item("Layer", "Merge Visible")?.toolTip == "Only one layer is visible."
                    }
                    s.newLayer()
                    guard let id = s.document.activeLayerID else {
                        Issue.record("Missing the active ink layer")
                        return
                    }
                    s.addMask(id, .hideAll)
                    s.setLocks(id, [.pixels])
                    await bar.expect("lock reason in the mask submenu") {
                        bar.item("Layer", "Layer Mask", "Apply")?.toolTip == "Unlock pixels and transparency to apply the layer mask."
                    }
                    s.setLocks(id, [])
                    await bar.expect("the ink layer mask can be applied") { bar.isEnabled("Layer", "Layer Mask", "Apply") }
                    bar.choose("Layer", "Layer Mask", "Apply")
                    #expect(s.history.current.name == "Apply Layer Mask")
                    await bar.expect("both ink layers can merge") {
                        bar.isEnabled("Layer", "Merge Down") && bar.isEnabled("Layer", "Merge Visible")
                    }
                    #expect(bar.press(14, .maskCommand))
                    #expect(s.history.current.name == "Merge Down")
                    s.undo()
                    await bar.expect("both ink layers can merge again") { bar.isEnabled("Layer", "Merge Visible") }
                    bar.choose("Layer", "Merge Visible")
                    #expect(s.history.current.name == "Merge Visible")
                    await bar.expect("the ink stack can be flattened") { bar.isEnabled("Layer", "Flatten Image") }
                    bar.choose("Layer", "Flatten Image")
                    #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == .paper(format))
                    await bar.expect("the flattened ink stack is already flat") {
                        bar.item("Layer", "Flatten Image")?.toolTip == "The image is already flat."
                    }
                }
            }
        }
    }

    @Test func nativeInkCanvasGeometryUsesItsOwnMenuAvailability() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                for format in CMYKFormat.allCases {
                    guard let profile = try? CMYKProfile.generic() else {
                        Issue.record("Missing the generic ink profile")
                        return
                    }
                    let doc = Document(size: IntSize(width: 32, height: 32), inkFormat: format, profile: profile,
                                       background: .paper(format))
                    let s = AppModel.shared.adopt(doc, name: "Ink geometry menus")
                    AppModel.shared.activeSession = s
                    await bar.expect("Canvas Size and Trim are enabled, Crop needs a selection") {
                        bar.isEnabled("Image", "Canvas Size…") && bar.isEnabled("Image", "Trim")
                            && bar.item("Image", "Crop")?.toolTip == "Make a selection first."
                    }
                    let reason = "Resampling and transforms are unavailable for native CMYK plates."
                    #expect(bar.item("Image", "Image Size…")?.toolTip == reason)
                    #expect(bar.item("Image", "Image Rotation")?.toolTip == reason)
                    let rect = IntRect(x: 3, y: 5, width: 17, height: 13)
                    s.setSelection(Selection(rect: rect, canvas: doc.size), name: "Select")
                    await bar.expect("A selection enables Crop") { bar.isEnabled("Image", "Crop") }
                    bar.choose("Image", "Crop")
                    #expect(s.document.size == rect.size)
                    #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == .paper(format))
                    bar.choose("Image", "Canvas Size…")
                    #expect(s.activeDialog == .canvasSize)
                    s.activeDialog = nil
                }
            }
        }
    }

    @Test func nativeInkPlacementCommandsRunFromTheLayerMenu() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                guard let profile = try? CMYKProfile.generic() else {
                    Issue.record("Missing the generic ink profile")
                    return
                }
                let size = IntSize(width: 64, height: 32)
                func inks(at x: Int) -> Layer {
                    var raster = CMYKRaster(format: .cmyk8, at: IntPoint(x: x, y: 5))
                    raster.fill(IntRect(x: x, y: 5, width: 4, height: 4), with: .black(.cmyk8))
                    return Layer(name: "Plates", content: .inks(raster))
                }
                let a = inks(at: 5), b = inks(at: 20)
                let group = Layer.group("Group", children: [b])
                var doc = Document(size: size, inkFormat: .cmyk8, profile: profile)
                doc.layers = [a, group]
                doc.setActiveLayer(a.id)
                doc.selectedLayerIDs = [a.id, group.id]
                let s = AppModel.shared.adopt(doc, name: "Ink placement menus")
                AppModel.shared.activeSession = s
                s.options.selection.alignTo = .canvas
                await bar.expect("Align and Distribute accept native plates") {
                    bar.isEnabled("Layer", "Align", "Left Edges") && bar.isEnabled("Layer", "Distribute", "Left Edges")
                }
                bar.choose("Layer", "Distribute", "Left Edges")
                #expect(s.document.layer(a.id)?.inkRaster?.offset.x == 0)
                #expect(s.document.layer(b.id)?.inkRaster?.offset.x == 60)
                s.undo()
                bar.choose("Layer", "Align", "Left Edges")
                #expect(s.document.layer(b.id)?.inkRaster?.offset.x == 0)
                #expect(bar.item("Edit", "Free Transform")?.toolTip == "Free Transform is unavailable for native CMYK plates.")
            }
        }
    }

    @Test func solidColorMatchesTheLayersPanelInEveryMode() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let app = AppModel.shared
                for mode in ColorMode.allCases where mode != .cmyk {
                    for depth in mode.supportedDepths {
                        let s = app.createDocument(.init(size: .init(width: 4, height: 4), colorMode: mode, bitDepth: depth))
                        app.activeSession = s
                        await bar.expect("\(mode) \(depth)") { bar.item("Image", "Mode", mode.displayName)?.state == .on }
                        for color in [RGBA(r: 0.91, g: 0.13, b: 0.47, a: 1), RGBA(white: 0.5), .black] {
                            app.foregroundColor = color
                            bar.choose("Layer ▸ New Fill Layer ▸ Solid Color")
                            let fromMenu = s.document.activeLayer?.content
                            s.addSolidColorLayer(s.document.grayCodeFromInterface(color))
                            guard case .solidColor(let a) = fromMenu, case .solidColor(let b) = s.document.activeLayer?.content else {
                                Issue.record("\(mode) \(depth): no fill layer")
                                continue
                            }
                            #expect(a == b, "\(mode) \(depth) \(color)")
                        }
                        app.close(s)
                    }
                }
            }
        }
    }

    @Test func gradientIsANewFillLayerInEveryModeButNativeCMYK() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let app = AppModel.shared
                await bar.expect("nothing is open") { bar.item("Layer", "New Fill Layer", "Gradient")?.isEnabled == false }
                for mode in ColorMode.allCases where mode != .cmyk {
                    for depth in mode.supportedDepths {
                        let s = app.createDocument(.init(size: .init(width: 4, height: 4), colorMode: mode, bitDepth: depth))
                        app.activeSession = s
                        await bar.expect("\(mode) \(depth)") { bar.isEnabled("Layer", "New Fill Layer", "Gradient") && bar.item("Image", "Mode", mode.displayName)?.state == .on }
                        let layers = s.document.allLayers.count
                        bar.choose("Layer ▸ New Fill Layer ▸ Gradient")
                        #expect(s.document.allLayers.count == layers + 1 && s.document.activeLayer?.kind == .gradientFill, "\(mode) \(depth)")
                        #expect(s.history.current.name == "New Fill Layer")
                        app.close(s)
                    }
                }
                let s = app.createDocument(.init(size: .init(width: 4, height: 4), colorMode: .cmyk))
                app.activeSession = s
                await bar.expect("native CMYK refuses it and says why") {
                    bar.item("Layer", "New Fill Layer", "Gradient")?.isEnabled == false
                        && bar.item("Layer", "New Fill Layer")?.toolTip == "Adjustment and fill layers are unavailable for native CMYK plates."
                }
            }
        }
    }

    @Test func patternIsANewFillLayerInEveryModeButNativeCMYK() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let app = AppModel.shared, store = PatternPresetStore(defaults: TestDefaults.make("menu-patterns")), path = "Layer ▸ New Fill Layer ▸ Pattern"
                app.patternStore = store
                await bar.expect("nothing is open") { bar.item(path)?.isEnabled == false }
                for mode in ColorMode.allCases where mode != .cmyk {
                    for depth in mode.supportedDepths {
                        let s = app.createDocument(.init(size: .init(width: 4, height: 4), colorMode: mode, bitDepth: depth))
                        app.activeSession = s
                        await bar.expect("\(mode) \(depth)") { bar.item(path)?.isEnabled == true && bar.item("Image", "Mode", mode.displayName)?.state == .on }
                        let layers = s.document.allLayers.count
                        bar.choose(path)
                        #expect(s.document.allLayers.count == layers + 1 && s.document.activeLayer?.kind == .patternFill, "\(mode) \(depth)")
                        #expect(s.history.current.name == "New Fill Layer")
                        app.close(s)
                    }
                }
                let s = app.createDocument(.init(size: .init(width: 4, height: 4)))
                app.activeSession = s
                for pattern in store.patterns { store.delete(id: pattern.id) }
                await bar.expect("without a pattern it says why") {
                    bar.item(path)?.isEnabled == false && bar.item(path)?.toolTip == "Define a pattern first." && bar.isEnabled("Layer", "New Fill Layer", "Gradient")
                }
                store.restoreDefaults()
                await bar.expect("and is back with one") { bar.item(path)?.isEnabled == true }
                app.activeSession = app.createDocument(.init(size: .init(width: 4, height: 4), colorMode: .cmyk))
                await bar.expect("native CMYK refuses it and says why") {
                    bar.item(path)?.isEnabled == false
                        && bar.item("Layer", "New Fill Layer")?.toolTip == "Adjustment and fill layers are unavailable for native CMYK plates."
                }
            }
        }
    }

    /// Layer ▸ Layer Style ▸ Pattern Overlay follows the library and the active layer, which needs no preset for one it has.
    @Test func patternOverlayNeedsAPatternOrALayerThatHasOne() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let app = AppModel.shared, store = PatternPresetStore(defaults: TestDefaults.make("menu-overlays")), path = "Layer ▸ Layer Style ▸ Pattern Overlay…"
                app.patternStore = store
                let s = app.createDocument(.init(size: .init(width: 4, height: 4)))
                app.activeSession = s
                await bar.expect("with a pattern") { bar.item(path)?.isEnabled == true && bar.item(path)?.toolTip?.isEmpty != false }
                for pattern in store.patterns { store.delete(id: pattern.id) }
                await bar.expect("without one it says why") {
                    bar.item(path)?.isEnabled == false && bar.item(path)?.toolTip == "Define a pattern first." && bar.isEnabled("Layer", "Layer Style", "Gradient Overlay…")
                }
                guard let id = s.document.activeLayerID else { Issue.record("no layer"); return }
                var style = LayerStyle()
                style.patternOverlay = PatternOverlayEffect(pattern: Pattern.builtInPresets[0])
                s.setLayerStyle(id, style, commit: "Layer Style")
                await bar.expect("the layer has one") { bar.item(path)?.isEnabled == true }
                bar.choose(path)
                #expect(s.activeDialog == .layerStyle(id))
                s.activeDialog = nil
                s.clearLayerStyle()
                await bar.expect("it has none again") { bar.item(path)?.isEnabled == false }
                store.restoreDefaults()
                await bar.expect("and is back with a pattern") { bar.item(path)?.isEnabled == true }
            }
        }
    }

    /// Keystrokes change none of the menus' answers once the first one can be undone, so they refresh and rebuild nothing.
    @Test func typingInTheInlineEditorLeavesTheMenusAlone() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let s = bar.openDocument(), editor = bar.openTypeEditor(s)
                editor.insert("a")
                await bar.expect("the first keystroke enables Undo") { bar.isEnabled("Edit", "Undo") && bar.title("Edit", key: "z") == "Undo" }
                await bar.pass(3)
                let refreshes = MenuRefresher.refreshCount, state = MenuState(.shared), rebuilt = Flag(), rows = s.structureRevision
                withObservationTracking {
                    _ = EditCommands(app: .shared).body; _ = SelectCommands().body; _ = TypeCommands().body; _ = LayerCommands().body
                    _ = s.layerRows.properties
                } onChange: { rebuilt.value = true }
                for ch in "typing" {
                    editor.insert(String(ch))
                    await bar.pass()
                }
                #expect(editor.text.string == "atyping")
                #expect(MenuRefresher.refreshCount == refreshes)
                #expect(MenuState(.shared) == state)
                #expect(!rebuilt.value, "no menu or panel reads anything a keystroke changes")
                #expect(s.structureRevision == rows)
            }
        }
    }

    @Test @MainActor func panningZoomingAndSelectingALayerLeaveTheMenusAlone() {
        _ = NSApplication.shared
        let app = AppModel.shared, active = app.activeSession
        var doc = Document(size: IntSize(width: 64, height: 64))
        doc.layers += (1...3).map { Layer.pixels("Layer \($0)") }
        doc.setActiveLayer(doc.layers[1].id)
        let s = app.adopt(doc, name: "Quiet")
        app.activeSession = s
        defer { app.close(s); app.activeSession = active }
        var v = s.viewport
        v.zoom = 1
        s.viewport = v
        func rebuilds(_ change: () -> Void) -> Bool {
            let fired = Flag()
            withObservationTracking {
                _ = FileCommands(app: app).body; _ = EditCommands(app: app).body; _ = ImageCommands().body
                _ = LayerCommands().body; _ = TypeCommands().body; _ = SelectCommands().body; _ = FilterCommands().body
                _ = ViewCommands().body; _ = WindowCommands(app: app).body; _ = HelpCommands(app: app).body
            } onChange: { fired.value = true }
            change()
            return fired.value
        }
        #expect(!rebuilds { v.center.x += 20; s.viewport = v })
        #expect(!rebuilds { v.zoom = 1.5; s.viewport = v })
        #expect(!rebuilds { s.selectLayer(s.document.layers[2].id) })
        #expect(s.document.activeLayerID == s.document.layers[2].id)
        #expect(rebuilds { s.activeDialog = .imageSize })
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var value: Bool { get { lock.withLock { fired } } set { lock.withLock { fired = newValue } } }
}

// MARK: - The app in the child process

private struct MenuBarApp: App {
    @MainActor static var script: (@MainActor (MenuBar) async -> Void)?

    /// Launches the app, runs `script` against its menu bar and exits. Never returns. Called in a child process.
    static func run(_ script: @escaping @MainActor (MenuBar) async -> Void) async {
        Thread.detachNewThread { sleep(90); exit(EXIT_FAILURE) }
        await MainActor.run {
            Self.script = script
            // Outside the main queue, which a nested run loop would leave blocked.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { MenuBarApp.main() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        while true { try? await Task.sleep(for: .seconds(60)) }
    }

    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let bar = MenuBar()
            AppModel.shared.openStartWindow = nil
            await bar.expect("the menu bar is built") { bar.item("Help", "Keyboard Shortcuts") != nil }
            UndoMenuTitles.install()
            await Self.script?(bar)
            Clipboard.current.releaseGlobally()
            exit(EXIT_SUCCESS)
        }
    }

    var body: some Scene {
        Window("Menus", id: "menus") { EmptyView() }
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .commands { ChromaCommands(app: .shared) }
    }
}

@MainActor private final class MenuBar {
    /// Items that need no document. Everything else Chroma puts in the menu bar has to be disabled without one.
    static let appWide: Set<String> = {
        var items: Set = ["File ▸ New…", "File ▸ Open…", "File ▸ Close", "Edit ▸ Color Settings…", "View ▸ Show ▸ Smart Guides",
                          "View ▸ Grid & Guides…", "View ▸ Snap", "View ▸ Snap To ▸ Guides", "View ▸ Snap To ▸ Layers",
                          "View ▸ Show ▸ Slices", "View ▸ Show ▸ Color Samplers", "View ▸ Show ▸ Artboard Outlines",
                          "View ▸ Snap To ▸ Document Bounds", "View ▸ Snap To ▸ Grid", "View ▸ Snap To ▸ All", "View ▸ Snap To ▸ None",
                          "View ▸ Show Performance HUD", "Window ▸ Reset Workspace", "Help ▸ Keyboard Shortcuts"]
        items.formUnion(LengthUnit.allCases.map { "View ▸ Ruler Units ▸ \($0.label)" })
        items.formUnion(PanelKind.allCases.map { "Window ▸ \($0.title)" })
        return items
    }()
    /// Menus macOS adds to ours.
    private static let system: Set = ["AutoFill", "Start Dictation", "Start Dictation…", "Emoji & Symbols", "Minimize", "Zoom", "Bring All to Front",
                                      "Services", "Open Recent"]

    private let window = NSWindow(contentRect: NSRect(x: -9000, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)

    init() {
        // An app that never takes focus has no key window, so this one answers for it, in this process only.
        KeyWindow.current = window
        let getter = #selector(getter: NSApplication.keyWindow)
        if let method = class_getInstanceMethod(NSApplication.self, getter),
           let ours = class_getInstanceMethod(KeyWindow.self, #selector(getter: KeyWindow.keyWindow)) {
            method_setImplementation(method, method_getImplementation(ours))
        }
        // This process has its own clipboard, so no test reads or replaces the person's.
        let general = NSSelectorFromString("generalPasteboard")
        if let method = class_getClassMethod(NSPasteboard.self, general),
           let ours = class_getClassMethod(Clipboard.self, #selector(Clipboard.generalPasteboard)) {
            method_setImplementation(method, method_getImplementation(ours))
        }
        precondition(NSPasteboard.general === Clipboard.current)
    }

    /// Lets the app handle `events` events, as it does when a person moves the pointer or types, then brings the
    /// menus up to date the way a shortcut does.
    func pass(_ events: Int = 1) async {
        for _ in 0..<events {
            if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(e, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        MenuRefresher.refreshIfNeeded()
    }

    /// Waits until SwiftUI has rebuilt the menus so that `condition` holds. Returns whether it did.
    @discardableResult func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            await pass()
            if condition() { return true }
        }
        return false
    }

    func expect(_ what: String, _ condition: () -> Bool) async {
        if await !wait(until: condition) { Issue.record("Never happened: \(what)") }
    }

    func expectOnlyAppWideItems(_ state: String, besides: Set<String> = []) async {
        let allowed = Self.appWide.union(besides)
        await wait { enabled == allowed }
        #expect(enabled.subtracting(allowed).sorted() == [], "enabled with nothing to act on: \(state)")
        #expect(allowed.subtracting(enabled).sorted() == [], "app-wide items stay enabled: \(state)")
    }

    func withPendingSelection(_ tool: ToolID, perform: (EditorSession) -> Void) async -> EditorSession {
        let size = IntSize(width: 600, height: 480)
        var image = PixelBuffer(width: 600, height: 480, fill: .white)
        image.paste(PixelBuffer(width: 300, height: 480, fill: .black), at: .zero)
        let layer = Layer.pixels("Halves", buffer: image, format: .rgba8)
        var document = Document(size: size, layers: [layer])
        document.setActiveLayer(layer.id)
        let s = AppModel.shared.adopt(document, name: "Halves")
        AppModel.shared.activeSession = s
        s.setActiveTool(tool)
        s.options.selection.wandSampleAllLayers = false
        s.options.selection.wandTolerance = 0
        s.options.selection.antiAlias = false
        s.options.selection.quickSelectionSampleAllLayers = false
        await pass(3)
        #expect(!isEnabled("Select", "Deselect"))
        #expect(!isEnabled("Select", "Modify", "Feather…") && !isEnabled("Select", "Select and Mask…"))
        #expect(!isEnabled("Layer", "Layer Mask", "Reveal Selection") && !isEnabled("Layer", "Layer Mask", "Hide Selection"))

        // Hold the worker until the menu has dispatched the command.
        let gate = DispatchSemaphore(value: 0), ready = AsyncStream<Void>.makeStream()
        let blocker = Task {
            try await SelectionWorker.masks.run {
                ready.continuation.yield(())
                if gate.wait(timeout: .now() + 15) == .timedOut { Issue.record("The selection worker timed out") }
                return .unchanged
            }
        }
        var started = ready.stream.makeAsyncIterator()
        _ = await started.next()
        for x in tool == .quickSelection ? [50.0, 450] : [50.0] {
            let event = ToolEvent(location: CGPoint(x: x, y: 100))
            s.activeTool.mouseDown(event, s)
            s.activeTool.mouseUp(event, s)
        }
        await pass(3)
        #expect(s.document.selection == nil && s.activeTool.hasPendingState)
        #expect(isEnabled("Select", "Deselect"))
        #expect(isEnabled("Select", "Grow") && isEnabled("Select", "Similar") && isEnabled("Image", "Crop"))
        #expect(isEnabled("Select", "Modify", "Feather…") && isEnabled("Select", "Select and Mask…"))
        #expect(isEnabled("Layer", "Layer Mask", "Reveal Selection") && isEnabled("Layer", "Layer Mask", "Hide Selection"))
        #expect(!isEnabled("Edit", "Cut") && !isEnabled("Layer", "New", "Layer via Cut"))
        perform(s)
        gate.signal()
        _ = await blocker.result
        await pass(3)
        return s
    }

    func openDocument() -> EditorSession {
        let s = AppModel.shared.adopt(Document(size: IntSize(width: 32, height: 32), background: .white), name: "Menus")
        AppModel.shared.activeSession = s
        return s
    }

    /// Puts the keyboard in `text`, or in no text at all.
    func focus(_ text: NSTextView?) {
        if let text, text.window == nil { window.contentView?.addSubview(text) }
        #expect(window.makeFirstResponder(text))
    }

    /// Starts a new text layer, as a click with the Type tool does, with the keyboard in its inline editor.
    func openTypeEditor(_ s: EditorSession) -> InlineTextEditorController {
        let tool = s.tool(for: .text), p = CGPoint(x: 4, y: 20)
        tool.mouseDown(ToolEvent(location: p, viewLocation: p), s)
        tool.mouseUp(ToolEvent(location: p, viewLocation: p), s)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(host)
        s.viewSize = host.bounds.size
        let editor = InlineTextEditorController(session: s, layerID: s.textEditingLayerID ?? LayerID(), hostView: host)
        #expect(window.firstResponder === editor.view)
        return editor
    }

    // MARK: Reading

    /// Every Chroma item as "Menu ▸ Submenu ▸ Title", for the items a person could choose now.
    var enabled: Set<String> {
        var result: Set<String> = []
        for top in NSApp.mainMenu?.items.dropFirst() ?? [] where !top.isHidden {
            visit(top, path: top.title) { path, item in if item.isEnabled { result.insert(path) } }
        }
        return result
    }

    private func visit(_ item: NSMenuItem, path: String, _ body: (String, NSMenuItem) -> Void) {
        guard let menu = item.submenu else { body(path, item); return }
        for child in menu.items where !child.isSeparatorItem && !child.isHidden && !Self.system.contains(child.title) {
            visit(child, path: path + " ▸ " + child.title, body)
        }
    }

    func item(_ path: String...) -> NSMenuItem? { item(path) }

    private func item(_ path: [String]) -> NSMenuItem? {
        let path = path.flatMap { $0.components(separatedBy: " ▸ ") }
        // The system's own View menu comes first and holds nothing of ours.
        var found = NSApp.mainMenu?.items.last { $0.title == path[0] }
        for title in path.dropFirst() { found = found?.submenu?.items.first { $0.title == title && !$0.isSeparatorItem } }
        return found
    }

    func isEnabled(_ path: String...) -> Bool { item(path)?.isEnabled == true }

    func title(_ menu: String, key: String) -> String? {
        item([menu])?.submenu?.items.first { $0.keyEquivalent == key && !$0.keyEquivalentModifierMask.contains(.shift) }?.title
    }

    // MARK: Using

    func choose(_ path: String...) {
        guard let item = item(path), let menu = item.menu, item.isEnabled else {
            Issue.record("Can't choose \(path.joined(separator: " ▸ "))")
            return
        }
        menu.performActionForItem(at: menu.index(of: item))
    }

    /// Presses a key the way `MenuRefresher` and AppKit handle one. Returns whether an item took it.
    func press(_ key: CGKeyCode, _ modifiers: CGEventFlags) -> Bool {
        guard let event = event(key, modifiers) else { return false }
        MenuRefresher.refreshIfNeeded()
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// Presses a key through the app's event dispatch, so its event monitors see it first.
    func send(_ key: CGKeyCode, _ modifiers: CGEventFlags) {
        if let event = event(key, modifiers) { NSApp.sendEvent(event) }
    }

    /// From a `CGEvent`, so the characters come from the keyboard layout as they do for a person. It is never posted.
    private func event(_ key: CGKeyCode, _ modifiers: CGEventFlags) -> NSEvent? {
        let cg = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: key, keyDown: true)
        cg?.flags = modifiers
        return cg.flatMap(NSEvent.init(cgEvent:))
    }
}

@MainActor private final class KeyWindow: NSObject {
    static var current: NSWindow?
    @objc dynamic var keyWindow: NSWindow? { KeyWindow.current }
}

@MainActor private final class Clipboard: NSObject {
    static let current = NSPasteboard.withUniqueName()
    @objc dynamic class func generalPasteboard() -> NSPasteboard { current }
}

/// Records the editing commands it receives. Nothing reaches the pasteboard.
private final class RecordingTextView: NSTextView {
    var actions: [String] = []
    convenience init() { self.init(frame: NSRect(x: 0, y: 0, width: 100, height: 20)) }
    override func cut(_ sender: Any?) { actions.append("cut") }
    override func copy(_ sender: Any?) { actions.append("copy") }
    override func paste(_ sender: Any?) { actions.append("paste") }
    override func selectAll(_ sender: Any?) { actions.append("selectAll") }
    @objc func undo(_ sender: Any?) { actions.append("undo") }
    @objc func redo(_ sender: Any?) { actions.append("redo") }
}

/// A document window off every screen whose full-screen state the test sets, so no space is created.
private final class DocumentWindow: NSWindow {
    var fullScreen = false
    private(set) var toggles = 0
    convenience init() {
        self.init(contentRect: NSRect(x: -9000, y: 0, width: 600, height: 400), styleMask: [.titled, .closable, .resizable],
                  backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        tabbingIdentifier = "chroma.menu-tests"
    }
    override var styleMask: NSWindow.StyleMask {
        get { fullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
    override func toggleFullScreen(_ sender: Any?) { toggles += 1 }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

extension MenuBarTests {
    @Test func nativeInkClippingUsesTheLayerMenuAndShortcut() async {
        await #expect(processExitsWith: .success) {
            await MenuBarApp.run { bar in
                let format = CMYKFormat.cmyk16
                guard let profile = try? CMYKProfile.generic() else {
                    Issue.record("Missing CMYK profile")
                    return
                }
                let document = Document(size: IntSize(width: 32, height: 32), inkFormat: format, profile: profile)
                let s = AppModel.shared.adopt(document, name: "CMYK Clipping")
                AppModel.shared.activeSession = s
                let create = "Create Clipping Mask", release = "Release Clipping Mask"
                await bar.expect("the bottom ink layer explains why it cannot clip") {
                    let item = bar.item("Layer", create)
                    return item?.isEnabled == false && item?.toolTip == "There's no layer below to clip to."
                }
                s.newLayer()
                await bar.expect("the upper ink layer can clip") { bar.isEnabled("Layer", create) }
                #expect(bar.press(5, [.maskCommand, .maskAlternate]))
                await bar.expect("the shortcut creates a clipping mask") { bar.isEnabled("Layer", release) }
                #expect(s.document.activeLayer?.isClippingMask == true)
                bar.choose("Layer", release)
                await bar.expect("the menu releases the clipping mask") { bar.isEnabled("Layer", create) }
                #expect(s.document.activeLayer?.isClippingMask == false)
            }
        }
    }
}
