import AppKit
import ChromaCore
@testable import ChromaUI
import SwiftUI
import Testing

/// The Swatches panel as a person works it: clicks, its menus, its popover and a drag.
@MainActor
@Suite(.serialized) struct SwatchesPanelTests {
    private func open(_ session: EditorSession? = nil, _ app: AppModel = AppModel(), width: CGFloat = 300) -> (AppModel, HostedSwatches) {
        let app = session?.app ?? app
        app.openWindow = nil
        return (app, HostedSwatches(SwatchesPanel().environment(session).environment(app), size: CGSize(width: width, height: 400)))
    }

    private func red(_ c: RGBA) -> Bool { c == RGBA(hex: "FF3B30") }

    // MARK: Using swatches

    @Test func aSwatchSaysItsNameAndHexAndSetsEitherColor() throws {
        let (app, panel) = open()
        defer { panel.close() }
        let swatch = try #require(panel.control("Red, #FF3B30"))
        #expect(swatch.help == "Red, #FF3B30. Click for foreground, ⌥-click for background.")
        panel.click("Red, #FF3B30")
        #expect(red(app.foregroundColor) && app.backgroundColor == .white)
        panel.click("Green, #34C759", modifiers: .option)
        #expect(red(app.foregroundColor), "⌥-click leaves the foreground alone")
        #expect(app.backgroundColor == RGBA(hex: "34C759"))
        #expect(panel.perform("Use as Background Color", on: "Blue, #007AFF"))
        #expect(red(app.foregroundColor) && app.backgroundColor == RGBA(hex: "007AFF"))
    }

    @Test func aSwatchConvertsIntoTheDocumentsProfileAndBack() throws {
        let app = AppModel()
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), colorProfile: .displayP3))
        let (_, panel) = open(session)
        defer { panel.close() }
        let red = try #require(RGBA(hex: "FF3B30"))
        panel.click("Red, #FF3B30")
        let converted = session.layerRows.document.profile.interface.fromSwatch(red)
        #expect(app.foregroundColor == converted && converted != red)
        panel.click("New Swatch")
        let added = try #require(app.swatches.last)
        #expect(abs(added.r - red.r) < 0.004 && abs(added.g - red.g) < 0.004 && abs(added.b - red.b) < 0.004)
    }

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.grayscale, .sixteen), (.lab, .sixteen)])
    func aSwatchBecomesWhatTheDocumentsColorControlsMean(_ mode: ColorMode, _ depth: BitDepth) throws {
        let app = AppModel()
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), colorProfile: .adobeRGB, colorMode: mode, bitDepth: depth))
        #expect(session.document.colorMode == mode && session.document.bitDepth == depth)
        let (_, panel) = open(session)
        defer { panel.close() }
        let red = try #require(RGBA(hex: "FF3B30")), green = try #require(RGBA(hex: "34C759"))
        let interface = session.layerRows.document.profile.interface
        panel.click("Red, #FF3B30")
        panel.click("Green, #34C759", modifiers: .option)
        #expect(app.foregroundColor == interface.fromSwatch(red) && app.backgroundColor == interface.fromSwatch(green))
        #expect((app.foregroundColor == red) == (mode == .grayscale), "gray controls show sRGB; the others show the working space")
    }

    @Test(arguments: [BitDepth.eight, .sixteen]) func aSwatchSeparatesIntoInksInCMYK(_ depth: BitDepth) throws {
        let app = AppModel()
        let session = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), colorMode: .cmyk, bitDepth: depth), profile: .generic())
        let (_, panel) = open(session)
        defer { panel.close() }
        let format = try #require(session.document.inkFormat), profile = try #require(session.document.cmykProfile)
        func ink(_ hex: String) throws -> CMYKSample { try profile.separating(#require(RGBA(hex: hex)), from: .sRGB, format: format) }
        panel.click("Red, #FF3B30")
        #expect(session.document.foregroundInk == (try ink("FF3B30")))
        panel.click("Green, #34C759", modifiers: .option)
        #expect(session.document.foregroundInk == (try ink("FF3B30")))
        #expect(session.document.backgroundInk == (try ink("34C759")))
        panel.click("New Swatch")
        #expect(app.swatches.last == session.inkSwatches?.foregroundRGB)
    }

    // MARK: Editing swatches

    @Test func newSwatchTakesTheForegroundColorAndItsHexAsItsName() throws {
        let (app, panel) = open()
        defer { panel.close() }
        app.foregroundColor = try #require(RGBA(hex: "123456"))
        panel.click("New Swatch")
        #expect(app.swatches.count == 19 && app.swatches.last == RGBA(hex: "123456"))
        #expect(panel.control("Swatch actions")?.isEnabled == true)
        #expect(panel.control("#123456")?.help == "#123456. Click for foreground, ⌥-click for background.")
        #expect(panel.popover == nil, "it asks for nothing")
    }

    @Test func aSwatchIsRenamedAndDeletedFromItsMenu() throws {
        let (app, panel) = open()
        defer { panel.close() }
        #expect(panel.choose("Rename…", over: "Red, #FF3B30"))
        #expect(panel.answer("Brand", "Rename"))
        #expect(panel.control("Brand, #FF3B30") != nil && panel.control("Red, #FF3B30") == nil)
        #expect(panel.choose("Delete", over: "Brand, #FF3B30"))
        #expect(panel.control("Brand, #FF3B30") == nil)
        #expect(app.swatches == AppModel.defaultSwatches.filter { !red($0) })
        panel.click("Orange, #FF9500")
        #expect(app.foregroundColor == RGBA(hex: "FF9500"), "its neighbor is still itself")
    }

    @Test func movingFromTheMenuStopsAtTheEndsAndSaysWhy() throws {
        let (app, panel) = open()
        defer { panel.close() }
        let first = try #require(panel.contextMenu(over: "White, #FFFFFF"))
        #expect(first.item("Move Left")?.isEnabled == false)
        #expect(first.item("Move Left")?.toolTip == "This is the first swatch in its group.")
        #expect(first.item("Move to Group")?.isEnabled == false)
        #expect(first.item("Move to Group")?.toolTip == "There is no other group.")
        #expect(panel.choose("Move Right", over: "White, #FFFFFF"))
        #expect(app.swatches.prefix(3).map(\.hex) == ["D9D9D9", "FFFFFF", "A6A6A6"])
        #expect(panel.choose("Move Left", over: "White, #FFFFFF"))
        #expect(app.swatches == AppModel.defaultSwatches)
        #expect(panel.contextMenu(over: "Gray, #8E8E93")?.item("Move Right")?.isEnabled == false)
    }

    // MARK: Groups

    @Test func groupsAreMadeFilledRenamedCollapsedAndDeleted() throws {
        let (app, panel) = open()
        defer { panel.close() }
        #expect(panel.control("Defaults")?.value == "Expanded")
        panel.click("New Group")
        #expect(panel.answer("Brand", "Add"))
        #expect(panel.control("Brand")?.value == "Empty")

        app.foregroundColor = try #require(RGBA(hex: "123456"))
        panel.click("New Swatch")
        #expect(panel.control("Brand")?.value == "Expanded", "a new swatch joins the last group")
        #expect(panel.choose("Move to Group", "Brand", over: "Red, #FF3B30"))
        #expect(app.swatches.suffix(2).map(\.hex) == ["123456", "FF3B30"])

        #expect(panel.choose("Rename…", over: "Brand"))
        #expect(panel.answer("Client", "Rename"))
        panel.click("Client")
        #expect(panel.control("Client")?.value == "Collapsed")
        #expect(panel.control("#123456") == nil && panel.control("White, #FFFFFF") != nil)
        panel.click("New Swatch")
        #expect(panel.control("Client")?.value == "Expanded", "a new swatch is never hidden")
        #expect(app.swatches.count == 20)
    }

    @Test func deletingAGroupAsksOnlyWhenItHasSwatches() throws {
        let (app, panel) = open()
        defer { panel.close() }
        panel.click("New Group")
        #expect(panel.answer(nil, "Add"))
        #expect(panel.choose("Delete", over: "Group 1"))
        #expect(panel.control("Group 1") == nil && panel.sheet == nil)

        #expect(panel.choose("Delete…", over: "Defaults"))
        #expect(panel.control("Defaults") != nil && app.swatches.count == 18, "it waits for the answer")
        #expect(panel.pressInSheet("Cancel"))
        #expect(panel.control("Defaults") != nil && app.swatches.count == 18)
        #expect(panel.choose("Delete…", over: "Defaults"))
        #expect(panel.pressInSheet("Delete Group"))
        #expect(panel.control("Defaults") == nil && app.swatches.isEmpty)

        panel.click("New Swatch")
        #expect(app.swatches.count == 1 && panel.control("Group 1") != nil, "a swatch always has a group")
    }
}

private extension NSMenu {
    func item(_ title: String) -> NSMenuItem? { items.first { $0.title == title } }
}

/// A panel in an offscreen window, read and operated as a person or an assistive app does.
@MainActor
final class HostedSwatches {
    struct Control { var label: String; var value: String; var help: String; var isEnabled: Bool; var frame: NSRect; var element: NSObject }

    let window: NSWindow
    let host: NSView

    init(_ view: some View, size: CGSize = CGSize(width: 300, height: 400), assistive on: Bool = true, scrolls: Bool = true) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        if on { assistive(true) }
        // A scroll view takes clicks and drops once it joins the window, in a later pass than the one that lays it out.
        func isScrolling(_ v: NSView) -> Bool { v is NSScrollView || v.subviews.contains(where: isScrolling) }
        for _ in 0..<100 where (on && controls.isEmpty) || (scrolls && !isScrolling(host)) { settle() }
    }

    func close() {
        assistive(false)
        window.close()
    }

    private func assistive(_ on: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on),
                                         with: "AXEnhancedUserInterface")
    }

    func settle() {
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
    }

    private static let operable: Set<NSAccessibility.Role> = [.button, .checkBox, .popUpButton, .menuButton, .textField]

    private func controls(in root: NSObject) -> [Control] {
        var found: [Control] = [], seen: Set<ObjectIdentifier> = []
        func visit(_ item: Any) {
            guard let node = item as? NSObject, seen.insert(ObjectIdentifier(node)).inserted else { return }
            if let role = Self.text(node, "accessibilityRole"), Self.operable.contains(NSAccessibility.Role(rawValue: role)) {
                let label = ["accessibilityLabel", "accessibilityTitle"].compactMap { Self.text(node, $0) }.first { !$0.isEmpty } ?? ""
                found.append(Control(label: label, value: Self.text(node, "accessibilityValue") ?? "", help: Self.text(node, "accessibilityHelp") ?? "",
                                     isEnabled: (node as AnyObject).isAccessibilityEnabled?() ?? false,
                                     frame: (node as AnyObject).accessibilityFrame?() ?? .zero, element: node))
            }
            (Self.attribute(node, "accessibilityChildren") as? [Any])?.forEach(visit)
        }
        visit(root)
        return found
    }

    var controls: [Control] { controls(in: host) }

    private static func attribute(_ node: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func text(_ node: NSObject, _ name: String) -> String? {
        let value = attribute(node, name)
        return value as? String ?? (value as? NSAttributedString)?.string
    }

    func control(_ label: String) -> Control? { controls.first { $0.label == label } }

    /// Runs an action assistive apps offer on a control.
    func perform(_ action: String, on label: String) -> Bool {
        guard let element = control(label)?.element,
              let actions = Self.attribute(element, "accessibilityCustomActions") as? [NSAccessibilityCustomAction],
              let found = actions.first(where: { $0.name == action }) else { return false }
        let done = found.handler?() ?? false
        settle()
        return done
    }

    // MARK: The pointer

    func point(over label: String, x: CGFloat = 0.5) -> CGPoint? {
        control(label).map { window.convertPoint(fromScreen: CGPoint(x: $0.frame.minX + $0.frame.width * x, y: $0.frame.midY)) }
    }

    private func event(_ type: NSEvent.EventType, at p: CGPoint, modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    func click(_ label: String, modifiers: NSEvent.ModifierFlags = []) {
        guard let p = point(over: label) else { Issue.record("nothing called \(label) to click"); return }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = event(type, at: p, modifiers: modifiers) { window.sendEvent(e) }
            settle()
        }
        settle()
    }

    func contextMenu(over label: String) -> NSMenu? {
        guard let p = point(over: label), let e = event(.rightMouseDown, at: p) else { return nil }
        for _ in 0..<20 {
            var view = host.hitTest(p)
            while let v = view {
                if let menu = v.menu(for: e) { menu.update(); return menu }
                view = v.superview
            }
            settle()
        }
        return nil
    }

    /// Chooses an item from a control's context menu. False when it isn't there or is disabled.
    func choose(_ titles: String..., over label: String) -> Bool {
        guard var menu = contextMenu(over: label) else { return false }
        for title in titles.dropLast() {
            guard let item = menu.item(title), item.isEnabled, let submenu = item.submenu else { return false }
            submenu.update()
            menu = submenu
        }
        guard let last = titles.last, let item = menu.item(last), item.isEnabled else { return false }
        menu.performActionForItem(at: menu.index(of: item))
        for _ in 0..<5 { settle() }
        return true
    }

    // MARK: What it opens

    var popover: NSWindow? { window.childWindows?.first }
    var sheet: NSWindow? { window.attachedSheet }

    /// Types `text` into the popover's field, or leaves what it offers, and presses `button`.
    func answer(_ text: String?, _ button: String) -> Bool {
        for _ in 0..<50 where popover == nil { settle() }
        guard let content = popover?.contentView else { return false }
        if let text {
            func field(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(field).first }
            for _ in 0..<50 where field(content) == nil { settle() }
            guard let field = field(content), content.window?.makeFirstResponder(field) == true, let editor = field.currentEditor() as? NSTextView else { return false }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            settle()
        }
        return press(button, in: content) { self.popover == nil }
    }

    func pressInSheet(_ title: String) -> Bool {
        func button(_ v: NSView) -> NSButton? { (v as? NSButton).flatMap { $0.title == title ? $0 : nil } ?? v.subviews.lazy.compactMap(button).first }
        for _ in 0..<50 where sheet?.contentView.flatMap(button) == nil { settle() }
        guard let button = sheet?.contentView.flatMap(button), button.isEnabled else { return false }
        button.performClick(nil)
        for _ in 0..<100 where sheet != nil { settle() }
        settle()
        return sheet == nil
    }

    private func press(_ button: String, in content: NSView, until done: () -> Bool) -> Bool {
        for _ in 0..<50 where !controls(in: content).contains(where: { $0.label == button }) { settle() }
        guard let found = controls(in: content).first(where: { $0.label == button }), found.isEnabled,
              (found.element as AnyObject).accessibilityPerformPress?() == true else { return false }
        for _ in 0..<100 where !done() { settle() }
        settle()
        return done()
    }
}
