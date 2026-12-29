import AppKit
import ChromaCore
@testable import ChromaUI
import SwiftUI
import Testing

/// Drags over the Swatches panel's real drop target. Only the window server can run a drag, and it would follow the real
/// pointer, so each test hands the panel what its own drag source offers (`SwatchStore.beginDrag`).
@MainActor
@Suite(.serialized) struct SwatchDragTests {
    private let app = AppModel()

    private func open(width: CGFloat = 300) -> HostedSwatches {
        app.openWindow = nil
        return HostedSwatches(SwatchesPanel().environment(app), size: CGSize(width: width, height: 400))
    }

    private func id(_ name: String) throws -> SwatchItem.ID {
        try #require(app.swatchStore.groups.lazy.flatMap(\.swatches).first { $0.name == name }).id
    }

    private func names(_ group: Int) -> [String] { app.swatchStore.groups[group].swatches.map(\.name) }

    /// The default dock's width, and one that wraps the defaults at another place.
    @Test(arguments: [300, 187] as [CGFloat]) func aSwatchLandsBesideTheOneUnderThePointer(width: CGFloat) throws {
        let panel = open(width: width)
        defer { panel.close() }
        let names0 = names(0)
        // Every swatch, on one half or the other, so each row and column is where the panel draws it.
        for (i, target) in names0.enumerated().dropFirst() {
            let after = i % 2 == 0
            #expect(panel.drop(app.swatchStore.beginDrag(try id("White")), on: try title(target), x: after ? 0.8 : 0.2))
            var expected = Array(names0.dropFirst())
            expected.insert("White", at: i - (after ? 0 : 1))
            #expect(names(0) == expected, "\(target)")
        }
        #expect(panel.drop(app.swatchStore.beginDrag(try id("White")), on: try title("15% Gray"), x: 0.2))
        #expect(panel.drop(app.swatchStore.beginDrag(try id("White")), on: try title("White"), x: 0.8))
        #expect(app.swatches == AppModel.defaultSwatches, "dropped on itself, it stays")
    }

    @Test func aSwatchDragsIntoOtherGroups() throws {
        let store = app.swatchStore
        let group = store.addGroup(name: "Brand").id
        store.addGroup(name: "Last")
        let panel = open()
        defer { panel.close() }
        func drag(_ name: String, _ target: String, _ x: CGFloat = 0.5) throws { #expect(panel.drop(store.beginDrag(try id(name)), on: target, x: x)) }
        try drag("Red", "Brand")
        #expect(names(1) == ["Red"], "into an empty group")
        try drag("Green", title("Red"), 0.2)
        try drag("Blue", "Brand")
        #expect(names(1) == ["Blue", "Green", "Red"], "an open group's header is above its first swatch")
        store.setExpanded(false, group: group)
        panel.settle()
        try drag("Pink", "Brand")
        #expect(names(1) == ["Blue", "Green", "Red", "Pink"], "a closed group takes it at its end")
        try drag("Pink", "Last")
        #expect(names(2) == ["Pink"])
        // The empty space under the last group belongs to it.
        #expect(panel.drop(store.beginDrag(try id("Red")), at: CGPoint(x: 250, y: 60)))
        #expect(names(2) == ["Pink", "Red"])
        #expect(app.swatches.count == 18)
    }

    @Test func whatIsNotASwatchIsRefused() throws {
        let panel = open()
        defer { panel.close() }
        #expect(!panel.drop(nil, on: try title("Red"), x: 0.2))
        _ = app.swatchStore.beginDrag(try id("White"))
        #expect(!panel.drop(nil, on: try title("Red"), x: 0.2), "even after a drag that was given up")
        #expect(app.swatches == AppModel.defaultSwatches)
    }

    @Test func aSwatchDeletedWhileItIsDraggedIsNotBroughtBack() throws {
        let panel = open()
        defer { panel.close() }
        let drag = app.swatchStore.beginDrag(try id("White"))
        app.swatchStore.delete(try id("White"))
        panel.settle()
        _ = panel.drop(drag, on: try title("Red"), x: 0.2)
        #expect(app.swatches == Array(AppModel.defaultSwatches.dropFirst()))
    }

    private func title(_ name: String) throws -> String { try #require(app.swatchStore.swatch(try id(name))).title }
}

private extension HostedSwatches {
    func drop(_ provider: NSItemProvider?, on label: String, x: CGFloat) -> Bool {
        guard let p = point(over: label, x: x) else { Issue.record("nothing called \(label) to drop on"); return false }
        return drop(provider, at: p)
    }

    /// Carries what `provider` offers, or plain text, over a point in the window and drops it. False when it is refused.
    func drop(_ provider: NSItemProvider?, at p: CGPoint) -> Bool {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let types = provider?.registeredTypeIdentifiers ?? [NSPasteboard.PasteboardType.string.rawValue]
        pasteboard.declareTypes(types.map { NSPasteboard.PasteboardType($0) }, owner: nil)
        for type in types { pasteboard.setData(Data("item".utf8), forType: NSPasteboard.PasteboardType(type)) }
        let info = FakeSwatchDrag(p, window, pasteboard)
        // The window server finds the frontmost registered view by where it is, whether or not clicks reach it.
        func target(_ v: NSView) -> NSView? {
            v.subviews.reversed().lazy.compactMap(target).first
                ?? (!v.registeredDraggedTypes.isEmpty && v.visibleRect.contains(v.convert(p, from: nil)) ? v : nil)
        }
        guard let view = target(host) else { return false }
        guard view.draggingEntered(info) != [], view.draggingUpdated(info) != [] else { view.draggingExited(info); return false }
        settle()
        guard view.prepareForDragOperation(info), view.performDragOperation(info) else { return false }
        view.concludeDragOperation(info)
        for _ in 0..<5 { settle() }
        return true
    }
}

@MainActor
private final class FakeSwatchDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingLocation: NSPoint
    let draggingPasteboard: NSPasteboard
    weak var draggingDestinationWindow: NSWindow?
    init(_ p: NSPoint, _ window: NSWindow, _ pasteboard: NSPasteboard) {
        draggingLocation = p
        draggingPasteboard = pasteboard
        super.init()
        draggingDestinationWindow = window
    }
    var draggingSourceOperationMask: NSDragOperation { [.move, .copy] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation { get { .none } set {} }
    var animatesToDestination: Bool { get { false } set {} }
    var numberOfValidItemsForDrop: Int { get { 1 } set {} }
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
