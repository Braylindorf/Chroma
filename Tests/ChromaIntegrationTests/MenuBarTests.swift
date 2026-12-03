import AppKit
import ChromaCore
@testable import ChromaUI
import Observation
import SwiftUI
import Testing

/// The menu bar as a person meets it: `ChromaCommands` in a running SwiftUI app, read from `NSApp.mainMenu` after
/// the refresh a shortcut gets. SwiftUI builds command menus only for an app it launched, so each test runs one
/// in a child process (an exit test) with no Dock icon, no focus and nothing on screen.
@Suite(.serialized) struct MenuBarTests {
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
                    "Edit ▸ Free Transform", "Edit ▸ Transform ▸ Flip Horizontal", "Image ▸ Mode ▸ Grayscale",
                    "Image ▸ Adjustments ▸ Levels…", "Image ▸ Duplicate", "Layer ▸ New ▸ Group", "Layer ▸ Duplicate Layer",
                    "Layer ▸ Layer Style ▸ Stroke…", "Layer ▸ Layer Mask ▸ Reveal All", "Layer ▸ Group Layers", "Select ▸ All",
                    "Select ▸ Subject", "Select ▸ Load Selection from Layer", "Filter ▸ Blur ▸ Gaussian Blur…", "View ▸ Zoom In",
                    "View ▸ Pixel Aspect Ratio ▸ Square Pixels", "View ▸ Rulers", "Window ▸ Hide Panels",
                ]
                let reasons = [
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
                #expect(bar.item("Filter ▸ Blur ▸ Gaussian Blur…")?.toolTip == "“\(s.document.activeLayer?.name ?? "")” isn't a pixel layer. Rasterize it first.")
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
                let actAtOnce = ["Layer ▸ New ▸ Layer", "Layer ▸ New Fill Layer ▸ Solid Color"] + adjustments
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

    /// The menu hands over `session.foregroundColor` and the Layers panel's button a gray-encoded interface color.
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
                            // The menu's only item, whatever its title.
                            if let menu = bar.item("Layer", "New Fill Layer")?.submenu { menu.performActionForItem(at: 0) }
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
                          "View ▸ Snap To ▸ Document Bounds", "View ▸ Snap To ▸ All", "View ▸ Snap To ▸ None",
                          "View ▸ Show Performance HUD", "Window ▸ Reset Workspace", "Help ▸ Keyboard Shortcuts"]
        items.formUnion(LengthUnit.allCases.map { "View ▸ Ruler Units ▸ \($0.label)" })
        items.formUnion(PanelKind.allCases.map { "Window ▸ \($0.title)" })
        return items
    }()
    /// Menus macOS adds to ours.
    private static let system: Set = ["AutoFill", "Start Dictation", "Emoji & Symbols", "Minimize", "Zoom", "Bring All to Front",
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
        // From a `CGEvent`, so the characters come from the keyboard layout as they do for a person. It is never posted.
        guard let cg = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: key, keyDown: true) else { return false }
        cg.flags = modifiers
        guard let event = NSEvent(cgEvent: cg) else { return false }
        MenuRefresher.refreshIfNeeded()
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }
}

@MainActor private final class KeyWindow: NSObject {
    static var current: NSWindow?
    @objc dynamic var keyWindow: NSWindow? { KeyWindow.current }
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
