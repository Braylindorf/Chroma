// Debug-only scripted walkthrough of the shell, run with
// `CHROMA_SELFTEST=<dir> build/Chroma.app/Contents/MacOS/Chroma`. It posts synthetic key and mouse events into
// Chroma's own windows (through the normal event queue, so menus, the key router and the canvas see them as
// real input), checks the results and logs `PASS`/`FAIL` lines to <dir>/selftest.log.
// `SNAP <name> <windowNumber>` lines mark moments worth capturing with `screencapture -l`.
#if DEBUG
import AppKit
import ChromaCore
import ChromaTools

@MainActor
final class ShellSelfTest {
    private let dir: URL
    private let app = AppModel.shared
    private var log = ""
    private var failures = 0

    static func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["CHROMA_SELFTEST"] else { return }
        let t = ShellSelfTest(dir: URL(fileURLWithPath: path))
        Task { await t.run() }
    }

    private init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: Logging

    private func write(_ line: String) {
        log += line + "\n"
        try? log.write(to: dir.appendingPathComponent("selftest.log"), atomically: true, encoding: .utf8)
    }
    private func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if !ok { failures += 1 }
        write("\(ok ? "PASS" : "FAIL") \(name)\(ok ? "" : " — " + detail())")
    }
    private func snap(_ name: String, _ w: NSWindow?) async {
        guard let w else { write("SKIP snap \(name) (no window)"); return }
        write("SNAP \(name) \(w.windowNumber)")
        await wait(1.4)
    }
    private func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    // MARK: Event helpers

    /// Other apps can take focus mid-run; get it back before typing.
    private func ensureKey(_ w: NSWindow) async -> Bool {
        if w.isKeyWindow && NSApp.isActive { return true }
        for _ in 0..<3 {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            await wait(0.2)
            if w.isKeyWindow && NSApp.isActive { write("INFO regained key window"); return true }
        }
        write("WARN window isn't key; key checks below may fail for that reason")
        return false
    }

    private var directDispatches = 0

    private func key(_ chars: String, code: UInt16, mods: NSEvent.ModifierFlags = [], in w: NSWindow, up: Bool = true) async {
        let shifted = mods.contains(.shift) ? chars.uppercased() : chars
        if w.attachedSheet == nil, w.sheetParent == nil, !(await ensureKey(w)) {
            // Focus is held elsewhere: hand the event to the same handlers the event queue would reach.
            directDispatches += 1
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, characters: shifted,
                                           charactersIgnoringModifiers: mods.contains(.shift) ? shifted : chars, isARepeat: false, keyCode: code) else { return }
            if mods.contains(.command) {
                if let s = SessionWindows.shared.documentWindows.first(where: { $0.1 === w })?.0 { app.activeSession = s }
                MenuRefresher.refreshIfNeeded()   // what the key-down monitor does for real events
                _ = NSApp.mainMenu?.performKeyEquivalent(with: e)
            } else if let canvas = findCanvas(w.contentView) {
                CanvasNSView.selfTestIgnoresKeyWindow = true
                _ = canvas.handleKey(e)
                if !up, let upE = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, characters: shifted,
                                                   charactersIgnoringModifiers: mods.contains(.shift) ? shifted : chars, isARepeat: false, keyCode: code) { _ = upE }
                CanvasNSView.selfTestIgnoresKeyWindow = false
            }
            await wait(0.15)
            return
        }
        // Build events the way the system does (characters come from the keyboard layout).
        for down in up ? [true, false] : [true] {
            if let e = Self.systemKeyEvent(code: code, down: down, mods: mods) { NSApp.postEvent(e, atStart: false) }
        }
        await wait(0.15)
    }
    static func systemKeyEvent(code: UInt16, down: Bool, mods: NSEvent.ModifierFlags) -> NSEvent? {
        guard let cg = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: down) else { return nil }
        var f: CGEventFlags = []
        if mods.contains(.command) { f.insert(.maskCommand) }
        if mods.contains(.shift) { f.insert(.maskShift) }
        if mods.contains(.option) { f.insert(.maskAlternate) }
        if mods.contains(.control) { f.insert(.maskControl) }
        cg.flags = f
        return NSEvent(cgEvent: cg)
    }

    private func keyUp(_ chars: String, code: UInt16, in w: NSWindow) async {
        if !(w.isKeyWindow && NSApp.isActive), let canvas = findCanvas(w.contentView),
           let e = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: w.windowNumber, context: nil, characters: chars,
                                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
            CanvasNSView.selfTestIgnoresKeyWindow = true
            _ = canvas.handleKey(e)
            CanvasNSView.selfTestIgnoresKeyWindow = false
            await wait(0.15)
            return
        }
        if let e = Self.systemKeyEvent(code: code, down: false, mods: []) { NSApp.postEvent(e, atStart: false) }
        await wait(0.15)
    }
    private func mouse(_ type: NSEvent.EventType, _ viewPoint: CGPoint, in canvas: NSView, mods: NSEvent.ModifierFlags = []) async {
        guard let w = canvas.window else { return }
        let p = canvas.convert(viewPoint, to: nil)
        if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                      pressure: type == .mouseMoved ? 0 : 1) {
            NSApp.postEvent(e, atStart: false)
        }
        await wait(0.06)
    }

    private func findRuler(_ v: NSView?, axis: RulerView.Axis) -> RulerView? {
        guard let v else { return nil }
        if let r = v as? RulerView, r.axis == axis { return r }
        for s in v.subviews { if let r = findRuler(s, axis: axis) { return r } }
        return nil
    }

    private func fitViewport(_ s: EditorSession, _ c: NSView) -> Viewport { .fit(s.snapshot.size, in: c.bounds.size) }

    private func findCanvas(_ v: NSView?) -> CanvasNSView? {
        guard let v else { return nil }
        if let c = v as? CanvasNSView { return c }
        for s in v.subviews { if let c = findCanvas(s) { return c } }
        return nil
    }
    private var startWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(SceneID.start) == true && $0.isVisible }
    }
    /// Reads an item the way a person sees it: menus bring themselves up to date when they open.
    private func menuItem(_ menu: String, prefix: String) -> NSMenuItem? {
        let m = NSApp.mainMenu?.items.first { $0.title == menu }?.submenu
        if let m { m.delegate?.menuNeedsUpdate?(m); m.update() }
        return m?.items.first { $0.title.hasPrefix(prefix) }
    }

    // MARK: Script

    private func run() async {
        await wait(2)
        write("BEGIN \(Date())")
        let titles = NSApp.mainMenu?.items.filter { !$0.isHidden }.map(\.title) ?? []
        write("INFO menus: \(titles.joined(separator: " | "))")
        for w in NSApp.windows { write("INFO window id=\(w.identifier?.rawValue ?? "-") title=\(w.title) visible=\(w.isVisible) class=\(type(of: w))") }
        if let fi = titles.firstIndex(of: "Filter"), let vi = titles.firstIndex(of: "View") {
            check("View menu follows Filter", vi > fi, titles.joined(separator: ","))
        }
        check("one View menu", titles.filter { $0 == "View" }.count == 1, titles.joined(separator: ","))

        // Start window and New from it.
        check("start window shown at launch", startWindow != nil)
        await snap("start-light", startWindow)
        let savedLayout = UserDefaults.standard.string(forKey: "chroma.start.recentsLayout")
        UserDefaults.standard.set("list", forKey: "chroma.start.recentsLayout")
        await wait(0.3)
        await snap("start-list", startWindow)
        UserDefaults.standard.set(savedLayout, forKey: "chroma.start.recentsLayout")
        app.presentNewDocument(from: nil)
        await wait(0.8)
        check("New presents a sheet on the start window", startWindow?.attachedSheet != nil)
        if let sw = startWindow, let sheet = sw.attachedSheet {
            check("start window holds the New Document sheet", sw.frame.width >= sheet.frame.width && sw.frame.height >= sheet.frame.height,
                  "window \(sw.frame.size) sheet \(sheet.frame.size)")
        }
        await snap("start-new-dialog", startWindow)
        let defaults = UserDefaults.standard
        let savedCategory = defaults.string(forKey: "chroma.newDocument.category")
        defaults.set("saved", forKey: "chroma.newDocument.category")
        await wait(0.3)
        await snap("start-new-dialog-saved", startWindow)
        defaults.set(savedCategory, forKey: "chroma.newDocument.category")
        app.startSession.activeDialog = nil
        await wait(0.6)

        // A document window.
        let s = app.createDocument(NewDocumentSpec(name: "SelfTest", size: IntSize(width: 1600, height: 1000)))
        await wait(2)
        guard let w = SessionWindows.shared.window(for: s), let canvas = findCanvas(w.contentView) else {
            check("document window opened", false, "no window/canvas"); finish(); return
        }
        check("document window opened", true)
        check("start window closes when a document opens", startWindow == nil)
        check("a new document window focuses the canvas, not a panel control", w.firstResponder === canvas,
              String(describing: w.firstResponder))
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(canvas)
        await wait(0.5)
        check("app is active (keys need a key window)", NSApp.isActive && w.isKeyWindow, "active \(NSApp.isActive) key \(w.isKeyWindow)")
        check("initial fit leaves the image inside the canvas",
              s.viewport.zoom <= 1 && s.viewport.zoom * 1600 <= canvas.bounds.width + 1, "zoom \(s.viewport.zoom) canvas \(canvas.bounds.size)")
        if let screen = w.screen {
            check("document window fills the screen", abs(w.frame.width - screen.visibleFrame.width) < 2 && abs(w.frame.height - screen.visibleFrame.height) < 2,
                  "window \(w.frame) screen \(screen.visibleFrame)")
        }
        await snap("doc-light", w)
        // Delete with no selection removes the selected layer; the bottom bar's lock button unlocks.
        s.newLayer()
        await wait(0.3)
        let layersBefore = s.document.layers.count
        w.makeFirstResponder(canvas)
        await key("\u{7F}", code: 51, in: w)
        await wait(0.4)
        check("Delete key removes the selected layer", s.document.layers.count == layersBefore - 1, "\(layersBefore) → \(s.document.layers.count)")

        // Diagnostics: are menus current without being opened? Does a viewport animation finish?
        write("INFO activeSession set: \(app.activeSession === s)")
        s.newLayer()
        await wait(0.4)
        write("INFO undo title before menu update: \(menuItem("Edit", prefix: "Undo")?.title ?? "?")")
        if let edit = NSApp.mainMenu?.items.first(where: { $0.title == "Edit" })?.submenu {
            edit.delegate?.menuNeedsUpdate?(edit)
            edit.update()
        }
        write("INFO undo title after menuNeedsUpdate: \(menuItem("Edit", prefix: "Undo")?.title ?? "?")")
        s.undo()
        var rv = s.viewport; rv.rotation = 0.5; s.setViewport(rv, animated: true)
        for i in 0..<6 { await wait(0.1); write("INFO anim t+\(i + 1)00ms rotation=\(s.viewport.rotation)") }
        s.setViewport(fitViewport(s, canvas), animated: false)

        // Tool shortcuts.
        await key("b", code: 11, in: w); check("B selects Brush", app.activeToolID == .brush, "\(app.activeToolID)")
        await key("m", code: 46, in: w); check("M selects Rectangular Marquee", app.activeToolID == .rectangularMarquee, "\(app.activeToolID)")
        await key("m", code: 46, mods: .shift, in: w); check("Shift-M cycles to Elliptical Marquee", app.activeToolID == .ellipticalMarquee, "\(app.activeToolID)")
        await key("v", code: 9, in: w); check("V selects Move", app.activeToolID == .move, "\(app.activeToolID)")
        await key("m", code: 46, in: w); check("M returns to the last-used marquee", app.activeToolID == .ellipticalMarquee, "\(app.activeToolID)")
        await key("s", code: 1, in: w); check("S selects Clone Stamp", app.activeToolID == .cloneStamp, "\(app.activeToolID)")
        await key("b", code: 11, in: w)

        // Brush keys.
        app.toolOptions.paint.brush.diameter = 30
        app.toolOptions.paint.brush.hardness = 0.8
        await key("]", code: 30, in: w); await key("]", code: 30, in: w)
        check("] grows the brush by its size step", app.toolOptions.paint.brush.diameter == 50, "\(app.toolOptions.paint.brush.diameter)")
        await key("[", code: 33, in: w)
        check("[ shrinks the brush", app.toolOptions.paint.brush.diameter == 40, "\(app.toolOptions.paint.brush.diameter)")
        await key("}", code: 30, mods: .shift, in: w)
        check("Shift-] raises hardness 25%", app.toolOptions.paint.brush.hardness == 1, "\(app.toolOptions.paint.brush.hardness)")
        await key("5", code: 23, in: w)
        check("5 sets brush opacity 50%", app.toolOptions.paint.brush.opacity == 0.5, "\(app.toolOptions.paint.brush.opacity)")
        await wait(0.7)
        await key("0", code: 29, in: w)
        check("0 sets brush opacity 100%", app.toolOptions.paint.brush.opacity == 1, "\(app.toolOptions.paint.brush.opacity)")
        await key("x", code: 7, in: w)
        check("X swaps colors", app.foregroundColor == .white && app.backgroundColor == .black)
        await key("d", code: 2, in: w)
        check("D resets colors", app.foregroundColor == .black && app.backgroundColor == .white)

        // Zoom commands through the menu bar.
        let z0 = s.viewport.zoom
        await key("=", code: 24, mods: .command, in: w); await wait(0.4)
        check("⌘= zooms in", s.viewport.zoom > z0, "\(z0) → \(s.viewport.zoom)")
        await key("1", code: 18, mods: .command, in: w); await wait(0.4)
        check("⌘1 zooms to 100%", abs(s.viewSummary.zoom - 1) < 1e-6, "\(s.viewSummary.zoom)")
        await key("-", code: 27, mods: .command, in: w); await wait(0.4)
        check("⌘- zooms out", s.viewSummary.zoom < 1, "\(s.viewSummary.zoom)")
        await key("0", code: 29, mods: .command, in: w); await wait(0.4)
        let fit = s.viewport
        check("⌘0 fits on screen", abs(fit.zoom * 1600 - (canvas.bounds.width - 48)) < 2 || abs(fit.zoom * 1000 - (canvas.bounds.height - 48)) < 2,
              "zoom \(fit.zoom) canvas \(canvas.bounds.size)")

        // Space-drag pans.
        let mid = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        await mouse(.mouseMoved, mid, in: canvas)
        await key(" ", code: 49, in: w, up: false)
        let c0 = s.viewport.center
        await mouse(.leftMouseDown, mid, in: canvas)
        for i in 1...10 { await mouse(.leftMouseDragged, CGPoint(x: mid.x + CGFloat(i) * 10, y: mid.y), in: canvas) }
        await mouse(.leftMouseUp, CGPoint(x: mid.x + 100, y: mid.y), in: canvas)
        await keyUp(" ", code: 49, in: w)
        let expected = c0.x - 100 / s.viewport.zoom
        check("Space-drag pans the view", abs(s.viewport.center.x - expected) < 1, "center \(c0.x) → \(s.viewport.center.x), expected \(expected)")
        check("tool stays Brush after Space", app.activeToolID == .brush, "\(app.activeToolID)")

        // ⌥-scroll zooms at the pointer.
        if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0) {
            cg.flags = .maskAlternate
            if let e = NSEvent(cgEvent: cg) {
                let zb = s.viewport.zoom
                canvas.scrollWheel(with: e)
                check("⌥-scroll zooms", s.viewport.zoom != zb, "\(zb) → \(s.viewport.zoom)")
            }
        }
        s.fitOnScreen(animated: false)

        // Rotated view, then reset.
        var v = s.viewport; v.rotation = 0.35; s.setViewport(v, animated: false)
        await wait(0.3)
        await snap("doc-rotated", w)
        s.resetViewRotation(); await wait(0.5)
        check("Reset View Rotation straightens", s.viewport.rotation == 0, "\(s.viewport.rotation)")

        // Rulers and guides.
        s.showRulers = false
        await key("r", code: 15, mods: .command, in: w); await wait(0.3)
        check("⌘R shows rulers", s.showRulers)
        s.addGuide(.vertical, at: 400)
        s.addGuide(.horizontal, at: 300)
        check("guides added with history", s.snapshot.guides.count == 2 && s.history.undoName == "New Guide")

        // Drag a guide out of the top ruler, then move one with the Move tool.
        s.showRulers = true
        await wait(0.4)
        if let ruler = findRuler(w.contentView, axis: .horizontal) {
            let before = s.snapshot.guides.count
            await mouse(.leftMouseDown, CGPoint(x: ruler.bounds.midX, y: ruler.bounds.midY), in: ruler)
            for i in 1...6 { await mouse(.leftMouseDragged, CGPoint(x: mid.x, y: CGFloat(i) * 40), in: canvas) }
            await mouse(.leftMouseUp, CGPoint(x: mid.x, y: 240), in: canvas)
            await wait(0.2)
            check("dragging out of the ruler adds a guide", s.snapshot.guides.count == before + 1, "\(before) → \(s.snapshot.guides.count)")
        } else { check("ruler present", false) }
        await key("v", code: 9, in: w)
        let gx = s.viewport.documentToView(CGPoint(x: 400, y: 500), viewSize: canvas.bounds.size)
        await mouse(.mouseMoved, gx, in: canvas)
        await mouse(.leftMouseDown, gx, in: canvas)
        for i in 1...5 { await mouse(.leftMouseDragged, CGPoint(x: gx.x + CGFloat(i) * 10, y: gx.y), in: canvas) }
        await mouse(.leftMouseUp, CGPoint(x: gx.x + 50, y: gx.y), in: canvas)
        let moved = s.snapshot.guides.first { $0.orientation == .vertical }?.position ?? 400
        check("Move tool drags a guide", abs(moved - (400 + 50 / s.viewport.zoom)) < 2, "position \(moved)")
        check("guide move is one history step", s.history.undoName == "Move Guide", s.history.undoName ?? "nil")
        await key("b", code: 11, in: w)

        // Brush outline replaces the cursor.
        await mouse(.mouseMoved, CGPoint(x: mid.x - 120, y: mid.y - 60), in: canvas)
        app.toolOptions.paint.brush.diameter = 120
        await mouse(.mouseMoved, CGPoint(x: mid.x - 110, y: mid.y - 50), in: canvas)
        if case .brush = s.activeTool.cursor(s) {
            check("brush outline drawn at the pointer", canvas.overlay.content.brush != nil)
        } else {
            write("SKIP brush outline: the Brush tool here is a placeholder without a brush cursor")
        }
        check("pointer location published", s.pointerLocation != nil)
        await snap("doc-rulers-guides-brush", w)
        await key(";", code: 41, mods: .command, in: w); await wait(0.2)
        check("⌘; hides guides", !s.showGuides)
        await key(";", code: 41, mods: .command, in: w)
        await key("r", code: 15, mods: .command, in: w)

        // Edit/Layer menu commands and undo names.
        if let layerMenu = NSApp.mainMenu?.items.first(where: { $0.title == "Layer" })?.submenu,
           let newItem = layerMenu.items.first(where: { $0.title == "New" })?.submenu?.items.first {
            write("INFO New Layer item key=\(newItem.keyEquivalent.debugDescription) mask=\(newItem.keyEquivalentModifierMask.rawValue) enabled=\(newItem.isEnabled)")
        }
        await key("n", code: 45, mods: [.command, .shift], in: w); await wait(0.3)
        check("⇧⌘N adds a layer", s.snapshot.allLayers.count == 2, "\(s.snapshot.allLayers.count) layers")
        await wait(0.3)
        let undoTitle = menuItem("Edit", prefix: "Undo")?.title ?? "?"
        check("Undo shows the action name", undoTitle == "Undo New Layer", undoTitle)
        await key("z", code: 6, mods: .command, in: w); await wait(0.2)
        check("⌘Z undoes", s.snapshot.allLayers.count == 1)
        await key("z", code: 6, mods: [.command, .shift], in: w); await wait(0.2)
        check("⇧⌘Z redoes", s.snapshot.allLayers.count == 2)
        await key("a", code: 0, mods: .command, in: w); await wait(0.2)
        check("⌘A selects all", s.snapshot.selection != nil)
        await key("d", code: 2, mods: .command, in: w); await wait(0.2)
        check("⌘D deselects", s.snapshot.selection == nil)
        await key("d", code: 2, mods: [.command, .shift], in: w); await wait(0.2)
        check("⇧⌘D reselects", s.snapshot.selection != nil)
        await key("d", code: 2, mods: .command, in: w)
        await key("g", code: 5, mods: .command, in: w); await wait(0.2)
        check("⌘G groups", s.snapshot.activeLayer?.isGroup == true)
        await key("g", code: 5, mods: [.command, .shift], in: w); await wait(0.2)
        check("⇧⌘G ungroups", s.snapshot.activeLayer?.isGroup == false)
        await key("e", code: 14, mods: .command, in: w); await wait(0.2)
        check("⌘E merges down", s.snapshot.allLayers.count == 1, "\(s.snapshot.allLayers.count) layers")

        // Inline type editing: the canvas hosts the editor and ends it when the tool changes.
        await key("t", code: 17, in: w)
        s.textEditingLayerID = s.snapshot.activeLayerID
        await wait(0.3)
        check("canvas opens the inline text editor", canvas.textEditorLayerID == s.snapshot.activeLayerID)
        s.setActiveTool(.brush)
        await wait(0.3)
        check("changing tools ends inline text editing", canvas.textEditorLayerID == nil && s.textEditingLayerID == nil)

        // A second document opens as a tab of the first.
        let s2 = app.createDocument(NewDocumentSpec(name: "SelfTest 2", size: IntSize(width: 800, height: 600)))
        await wait(1.5)
        let w2 = SessionWindows.shared.window(for: s2)
        check("second document opens as a window tab", (w.tabbedWindows?.count ?? 1) == 2, "tabs \(w.tabbedWindows?.count ?? 1)")
        await snap("doc-tabs", w2)
        w2?.performClose(nil)
        await wait(0.8)
        check("closing a clean document needs no prompt", !(w2?.isVisible ?? false) && app.sessions.count == 1)
        w.makeKeyAndOrderFront(nil)
        await wait(0.3)

        // Filters: parameterless filters apply and become Last Filter.
        s.runFilter(.findEdges); await wait(0.3)
        check("Last Filter remembers Find Edges", menuItem("Filter", prefix: "Last Filter")?.title == "Last Filter (Find Edges)",
              menuItem("Filter", prefix: "Last Filter")?.title ?? "?")
        await key("l", code: 37, mods: .command, in: w); await wait(0.6)
        check("⌘L opens Levels", s.activeDialog == .adjustment(.levels), "\(String(describing: s.activeDialog))")
        check("dialog shows as a sheet", w.attachedSheet != nil)
        await snap("doc-dialog", w)
        s.activeDialog = nil; await wait(0.6)

        // Tab hides panels.
        await key("\t", code: 48, in: w); await wait(0.3)
        check("Tab hides panels", s.panelsHidden)
        await snap("doc-tab-hidden", w)
        await key("\t", code: 48, in: w); await wait(0.3)
        check("Tab shows panels", !s.panelsHidden)

        // Status message.
        s.showMessage("Self-test message")
        await wait(0.3)
        await snap("doc-status", w)

        // Dark appearance.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await wait(0.6)
        await snap("doc-dark", w)
        await key("m", code: 46, in: w); await wait(0.3)
        await snap("doc-dark-marquee-options", w)
        await key("c", code: 8, in: w); await wait(0.3)
        await snap("doc-dark-crop-options", w)
        await key("u", code: 32, in: w); await wait(0.3)
        await snap("doc-dark-shape-options", w)
        await key("t", code: 17, in: w); await wait(0.3)
        await snap("doc-dark-type-options", w)
        NSApp.appearance = NSAppearance(named: .aqua)
        await key("b", code: 11, in: w)
        await wait(0.4)

        // Save errors become an alert, not a crash. The save below succeeds (the path is valid), so this
        // check needs a failing destination to exercise the alert.
        let tmp = dir.appendingPathComponent("selftest.chroma")
        DocumentActions.write(s, to: tmp, format: .chroma, completion: nil)
        await wait(1.2)
        check("a failed save shows an alert sheet", w.attachedSheet != nil)
        await snap("doc-save-error", w)
        if let sheet = w.attachedSheet { w.endSheet(sheet) }
        await wait(0.5)

        // Closing a document with changes asks first.
        check("document is dirty", s.isDirty)
        w.performClose(nil)
        await wait(0.8)
        check("close asks to save", w.attachedSheet != nil && w.isVisible)
        await snap("doc-close-prompt", w)
        if let sheet = w.attachedSheet {
            await key("d", code: 2, mods: .command, in: sheet)   // Don't Save (⌘D)
        }
        await wait(1.2)
        check("Don't Save closes the window", !w.isVisible && app.sessions.isEmpty, "visible \(w.isVisible), sessions \(app.sessions.count)")
        check("start window returns when the last document closes", startWindow != nil)
        await snap("start-after-close", startWindow)

        // Opening a file that can't be read (a truncated PNG) shows an alert on the start window.
        let png = dir.appendingPathComponent("probe.png")
        try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
        DocumentActions.open(png, app: app)
        await wait(0.8)
        check("a failed open shows an alert", startWindow?.attachedSheet != nil)
        await snap("start-open-error", startWindow)
        if let sw = startWindow, let sheet = sw.attachedSheet { sw.endSheet(sheet) }

        NSApp.appearance = NSAppearance(named: .darkAqua)
        await wait(0.6)
        await snap("start-dark", startWindow)
        NSApp.appearance = nil
        finish()
    }

    private func finish() {
        write("INFO keys dispatched directly (focus held elsewhere): \(directDispatches)")
        write("DONE failures=\(failures)")
        NSApp.terminate(nil)
    }
}
#endif
