import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

/// Chroma's real scenes: the Settings window and where document windows open. Each test runs the app in a child process
/// (an exit test) with no Dock icon, no focus and only transparent windows.
@Suite(.serialized) struct SettingsWindowTests {
    @Test func startWindowSearchShortcut() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                guard let start = NSApp.windows.first(where: { $0.isVisible && $0.title == "Welcome to Chroma" })
                else { Issue.record("No Start window"); return }
                ui.key = start
                AssistiveClient.begin(start)
                defer { AssistiveClient.end(start) }
                await ui.pass(5)
                let panel = HostedPanel(reading: start)
                guard panel.press("Templates") else { Issue.record("No Templates button"); return }
                await ui.expect("Templates opens") { panel.field("Search templates") != nil }
                start.makeFirstResponder(nil)
                await ui.pass(3)
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                   windowNumber: start.windowNumber, context: nil, characters: "f",
                                                   charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)
                else { Issue.record("No ⌘F event"); return }
                #expect(start.performKeyEquivalent(with: event))
                await ui.expect("⌘F focuses the template field") { ui.fields(in: start).first?.currentEditor() != nil }
                if !panel.press("Home") { Issue.record("No Home button") }
            }
        }
    }

    @Test func startWindowFillsDesktopAndCanBeResized() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                guard let start = NSApp.windows.first(where: { $0.isVisible && $0.title == "Welcome to Chroma" }),
                      let screen = start.screen else { Issue.record("No Start window"); return }
                await ui.pass(5)
                #expect(start.frame == screen.visibleFrame)
                #expect(!start.styleMask.contains(.fullScreen))
                #expect(start.styleMask.contains(.resizable))
                #expect(start.contentMaxSize.width > start.contentMinSize.width)
                await ui.snapshot(start, "start")
                start.setContentSize(NSSize(width: 960, height: 660))
                await ui.pass(5)
                #expect(start.contentView?.bounds.width == 960)
                ui.press(45) // ⌘N
                await ui.expect("New Document is attached to Start") { start.attachedSheet != nil }
                #expect(start.contentView?.bounds.width == 960)
            }
        }
    }

    @Test func closingTheLastDocumentBringsStartBackWithTheWindowPreference() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                let window = await ui.openWindow("Untitled")
                await ui.expect("Start goes away") { !NSApp.windows.contains { $0.isVisible && $0.title == "Welcome to Chroma" } }
                AppModel.shared.preferences.fillsScreen = false
                window?.close()
                await ui.expect("Start returns") { NSApp.windows.contains { $0.isVisible && $0.title == "Welcome to Chroma" } }
                await ui.pass(5)
                guard let start = NSApp.windows.first(where: { $0.isVisible && $0.title == "Welcome to Chroma" }),
                      let screen = start.screen else { Issue.record("No Start window"); return }
                if screen.visibleFrame.width > 1180 { #expect(start.frame.width < screen.visibleFrame.width) }
            }
        }
    }

    @Test func commandCommaOpensOneWindowAndEscapeOrCommandWClosesIt() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                #expect(AppModel.shared.sessions.isEmpty, "with no document open")
                let comma: CGKeyCode = 43, w: CGKeyCode = 13, escape: CGKeyCode = 53
                ui.press(comma)
                await ui.expect("Settings opens") { ui.settings.count == 1 && ui.settings.first?.title == "General" }
                let window = ui.settings.first
                #expect(window?.toolbar?.items.map(\.label).filter { !$0.isEmpty } == ["General", "Units & Grid", "Performance", "Color"])
                #expect(window?.tabbingMode == .disallowed || window?.tabbedWindows == nil)
                ui.press(comma)
                await ui.pass()
                #expect(ui.settings.count == 1 && ui.settings.first === window, "one instance")

                for pane in SettingsPane.allCases {
                    AppModel.shared.settingsPane = pane
                    await ui.expect("\(pane.title) is shown") { ui.settings.first?.title == pane.title }
                    await ui.pass(5)
                    let size = ui.settings.first?.contentLayoutRect.size ?? .zero
                    #expect(size.width >= 400 && size.width <= 520 && size.height >= 60 && size.height <= 520, "\(pane.title) is sized to its content: \(size)")
                    await ui.snapshot(ui.settings.first, pane.rawValue)
                    ui.type(escape, in: window)
                    await ui.expect("Escape closes \(pane.title)") { ui.settings.isEmpty }
                    ui.press(comma)
                    await ui.expect("it opens again where it was") { ui.settings.first?.title == pane.title }
                }
                // The field the keyboard starts in, or one the person clicked.
                AppModel.shared.settingsPane = .general
                await ui.pass(5)
                for label in ["General", "Units & Grid"] {
                    if label == "Units & Grid" { AppModel.shared.settingsPane = .unitsAndGrid; await ui.pass(5) }
                    let window = ui.settings.first, field = ui.fields(in: window).first
                    #expect(field != nil && window?.makeFirstResponder(field) == true, "\(label) has a number field")
                    await ui.pass()
                    ui.type(escape, in: window)
                    await ui.expect("Escape closes \(label) from a field") { ui.settings.isEmpty }
                    ui.press(comma)
                    await ui.expect("and it opens again") { ui.settings.count == 1 }
                }
                ui.key = ui.settings.first
                ui.press(w)
                await ui.expect("⌘W closes it") { ui.settings.isEmpty }
            }
        }
    }

    @Test func itOpensOverADocumentAndItsDialog() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                let s = await ui.open("Front")
                ui.choose("View", "Grid & Guides…")
                await ui.expect("Grid & Guides… opens its pane") { ui.settings.first?.title == "Units & Grid" }
                ui.settings.first?.close()
                await ui.expect("closed") { ui.settings.isEmpty }
                AppModel.shared.activeSession = s
                s.activeDialog = .imageSize
                await ui.expect("the dialog is up") { SessionWindows.shared.window(for: s)?.attachedSheet != nil }
                ui.press(43)
                await ui.expect("⌘, works while a dialog is open") { ui.settings.count == 1 }
                #expect(s.activeDialog != nil)

                // The menus and the window show the same preferences.
                CanvasPreferences.shared.rulerUnit = .picas
                await ui.expect("the menu shows the unit the window set") { ui.item("View", "Ruler Units", "Picas")?.state == .on }
                ui.choose("View", "Ruler Units", "Inches")
                #expect(CanvasPreferences.shared.rulerUnit == .inches)
            }
        }
    }

    /// A scene can bring its own File items, which take the place of Chroma's when it comes after the one with the commands.
    @Test func theFileMenuKeepsItsItemsWithEveryScene() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                @MainActor func titles() -> [String] { (ui.item("File")?.submenu?.items ?? []).filter { !$0.isSeparatorItem && !$0.isHidden }.map(\.title) }
                let expected = ["New…", "Open…", "Open Recent", "Close", "Close All", "Save", "Save As…", "Export", "Page Setup…", "Print…"]
                #expect(titles() == expected, "no document")
                let s = await ui.open("Front")
                // An app that never takes focus has no main window to make it the active one.
                AppModel.shared.activeSession = s
                await ui.expect("Save is ready") { ui.item("File", "Save")?.isEnabled == true && ui.item("File", "Save As…")?.isEnabled == true }
                #expect(titles() == expected, "a document")
                let keys = [ui.item("File", "Save")?.keyEquivalent, ui.item("File", "Close")?.keyEquivalent]
                #expect(keys == ["s", "w"])
                let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).chroma")
                defer { try? FileManager.default.removeItem(at: url) }
                s.fileURL = url
                s.newLayer()
                await ui.expect("the new layer can be saved") { s.isDirty }
                ui.choose("File", "Save")
                await ui.expect("the file is written") { FileManager.default.fileExists(atPath: url.path) && !s.isDirty }
            }
        }
    }

    /// With every scene, the menus have the items SwiftUI and AppKit add for them, such as Settings…
    @Test func theShortcutsListHasTheWholeAppsMenus() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                // The app's delegate does this.
                MainMenu.install()
                MenuShortcutAudit.run("no window")
                let s = await ui.open("Front")
                await ui.pass(5)
                MenuShortcutAudit.run("a document window")
                let curves = ui.item("Image", "Adjustments", "Curves…"), minimize = ui.item("Window", "Minimize")
                #expect(curves?.keyEquivalent == "m" && curves?.keyEquivalentModifierMask == .command)
                #expect(minimize?.keyEquivalent == "m" && minimize?.keyEquivalentModifierMask == [.command, .control])
                s.activeDialog = .keyboardShortcuts
                await ui.pass(5)
                MenuShortcutAudit.run("the dialog is open")
                #expect(MenuShortcutAudit.list.contains { $0.section == "Chroma" && $0.name == "Settings" && $0.keys == "⌘," })
            }
        }
    }

    @Test func documentsOpenInTabsOrWindowsAsChosen() async {
        await #expect(processExitsWith: .success) {
            await SettingsApp.run { ui in
                let prefs = AppModel.shared.preferences
                let first = await ui.openWindow("1"), second = await ui.openWindow("2")
                await ui.expect("the second joins the first") { (first?.tabbedWindows ?? []).contains { $0 === second } && first !== second }
                if let screen = first?.screen { #expect(first?.frame == screen.visibleFrame) }

                prefs.opensDocumentsAsTabs = false
                let third = await ui.openWindow("3")
                await ui.pass(10)
                #expect(third != nil && (third?.tabbedWindows?.count ?? 1) == 1 && first?.tabbedWindows?.count == 2, "its own window")
                third?.orderOut(nil)
                third?.makeKeyAndOrderFront(nil)
                await ui.pass(5)
                #expect((third?.tabbedWindows?.count ?? 1) == 1, "and it stays apart when it comes back on screen")
                #expect(third?.tabbingMode != .disallowed, "a person can still merge it into tabs")
                prefs.fillsScreen = false
                let fourth = await ui.openWindow("4")
                await ui.pass(10)
                #expect((fourth?.tabbedWindows?.count ?? 1) == 1)
                // On a screen no larger than a new window, the window fills it either way.
                if let visible = fourth?.screen?.visibleFrame, visible.width > 1440 || visible.height > 900 {
                    #expect(fourth?.frame != visible)
                }

                prefs.opensDocumentsAsTabs = true
                let fifth = await ui.openWindow("5")
                await ui.expect("tabs again") { (fifth?.tabbedWindows?.count ?? 1) > 1 }
            }
        }
    }
}

private struct SettingsApp: App {
    @MainActor static var script: (@MainActor (SettingsUI) async -> Void)?

    /// Launches the app, runs `script` and exits. Never returns. Called in a child process.
    static func run(_ script: @escaping @MainActor (SettingsUI) async -> Void) async {
        Thread.detachNewThread { sleep(120); exit(EXIT_FAILURE) }
        await MainActor.run {
            Self.script = script
            // Outside the main queue, which a nested run loop would leave blocked.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { SettingsApp.main() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        while true { try? await Task.sleep(for: .seconds(60)) }
    }

    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let saved = Set(UserDefaults.standard.dictionaryRepresentation().keys)
            let unit = UserDefaults.standard.string(forKey: "chroma.rulerUnit")
            let ui = SettingsUI()
            await ui.expect("the app is up") { ui.item("Help", "Keyboard Shortcuts") != nil && ui.item("Window", "Welcome to Chroma") != nil }
            // An app that never takes focus doesn't open its Start window by itself.
            ui.choose("Window", "Welcome to Chroma")
            await ui.expect("the Start window is up") { AppModel.shared.openWindow != nil }
            await Self.script?(ui)
            // Window frames and the ruler unit, which belong to whoever runs the tests.
            for key in UserDefaults.standard.dictionaryRepresentation().keys where !saved.contains(key) { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.set(unit, forKey: "chroma.rulerUnit")
            exit(EXIT_SUCCESS)
        }
    }

    var body: some Scene { ChromaScenes() }
}

@MainActor private final class SettingsUI {
    /// An app that never takes focus has no key window, so this one answers for it.
    var key: NSWindow? { get { WindowStandIns.key } set { WindowStandIns.key = newValue } }

    init() {
        func replace(_ type: AnyClass, _ selector: Selector, _ ours: Selector) {
            if let a = class_getInstanceMethod(type, selector), let b = class_getInstanceMethod(WindowStandIns.self, ours) {
                method_setImplementation(a, method_getImplementation(b))
            }
        }
        replace(NSApplication.self, #selector(getter: NSApplication.keyWindow), #selector(getter: WindowStandIns.keyWindow))
        let hide: @Sendable (Notification) -> Void = { _ in
            MainActor.assumeIsolated { for w in NSApp.windows where w.alphaValue != 0 { w.alphaValue = 0; w.ignoresMouseEvents = true } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: .main, using: hide)
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main, using: hide)
    }

    var settings: [NSWindow] {
        NSApp.windows.filter { w in w.isVisible && SettingsPane.allCases.contains { $0.title == w.title } }
    }

    func pass(_ turns: Int = 1) async {
        for _ in 0..<turns {
            if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(e, atStart: false) }
            try? await Task.sleep(for: .milliseconds(30))
        }
        MenuRefresher.refreshIfNeeded()
    }

    func expect(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<200 {
            await pass()
            if condition() { return }
        }
        Issue.record("Never happened: \(what). Windows: \(NSApp.windows.filter(\.isVisible).map(\.title))")
    }

    func open(_ name: String) async -> EditorSession {
        let s = AppModel.shared.adopt(Document(size: IntSize(width: 32, height: 32), background: .white), name: name)
        await expect("\(name) has a window") { SessionWindows.shared.window(for: s)?.isVisible == true }
        return s
    }

    func openWindow(_ name: String) async -> NSWindow? { SessionWindows.shared.window(for: await open(name)) }

    func item(_ path: String...) -> NSMenuItem? { item(path) }
    private func item(_ path: [String]) -> NSMenuItem? {
        var found = NSApp.mainMenu?.items.last { $0.title == path[0] }
        for title in path.dropFirst() { found = found?.submenu?.items.first { $0.title == title && !$0.isSeparatorItem } }
        return found
    }
    func choose(_ path: String...) {
        guard let item = item(path), let menu = item.menu, item.isEnabled else { Issue.record("Can't choose \(path)"); return }
        menu.performActionForItem(at: menu.index(of: item))
    }

    private func event(_ key: CGKeyCode, _ flags: CGEventFlags) -> NSEvent? {
        let cg = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: key, keyDown: true)
        cg?.flags = flags
        return cg.flatMap(NSEvent.init(cgEvent:))
    }
    /// ⌘ and a key, as the menu bar gets it.
    func press(_ key: CGKeyCode) {
        MenuRefresher.refreshIfNeeded()
        if let e = event(key, .maskCommand) { #expect(NSApp.mainMenu?.performKeyEquivalent(with: e) == true, "⌘ and key \(key)") }
    }
    /// A plain key in a window.
    func type(_ key: CGKeyCode, in window: NSWindow?) {
        guard let window, let e = event(key, []), let inWindow = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: e.timestamp, windowNumber: window.windowNumber, context: nil,
            characters: e.characters ?? "", charactersIgnoringModifiers: e.charactersIgnoringModifiers ?? "", isARepeat: false, keyCode: key)
        else { return }
        window.sendEvent(inWindow)
    }

    func fields(in window: NSWindow?) -> [NSTextField] {
        func visit(_ v: NSView) -> [NSTextField] {
            ((v as? NSTextField).map { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor ? [$0] : [] } ?? []) + v.subviews.flatMap(visit)
        }
        return window?.contentView.map(visit) ?? []
    }

    /// With `CHROMA_PANEL_SNAPSHOTS`, writes the window in light and dark to that folder.
    func snapshot(_ window: NSWindow?, _ name: String) async {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"], let window, let frame = window.contentView?.superview else { return }
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            await pass(15)
            frame.layoutSubtreeIfNeeded()
            guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("settings-\(name)-\(mode).png"))
        }
        NSApp.appearance = nil
    }
}

@MainActor private final class WindowStandIns: NSObject {
    static var key: NSWindow?
    @objc dynamic var keyWindow: NSWindow? { WindowStandIns.key }
}
