import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Foundation
import Observation
import Testing

/// What a commit invalidates. Each test observes one model SwiftUI reads and checks that edits which don't
/// change what it shows leave it unwritten (an unwritten observable can't re-render its views).
@MainActor
@Suite struct CommitObservationTests {
    /// Background and three painted layers; the first is active.
    private func makeSession() -> (EditorSession, [LayerID]) {
        var d = Document(size: IntSize(width: 512, height: 512), background: .white)
        var ids: [LayerID] = []
        for i in 0..<3 {
            var buf = PixelBuffer(width: 64, height: 64)
            buf.fill(RGBA(r: 1, g: 0, b: 0))
            let l = Layer.pixels("Paint \(i)", buffer: buf, at: IntPoint(x: i * 100, y: 40))
            ids.append(l.id)
            d.layers.append(l)
        }
        d.setActiveLayer(ids[0])
        return (EditorSession(document: d, name: "Test", app: AppModel()), ids)
    }

    /// True when `body` writes anything `read` observes.
    private func invalidates(_ read: @escaping @MainActor () -> Void, _ body: () -> Void) -> Bool {
        let flag = Flag()
        withObservationTracking { read() } onChange: { flag.set() }
        body()
        return flag.value
    }

    private func paint(_ s: EditorSession, _ id: LayerID, at p: IntPoint = IntPoint(x: 10, y: 50)) {
        s.document.updateLayer(id) { l in
            l.withPixels { r in
                var px = PixelBuffer(width: 8, height: 8)
                px.fill(RGBA(r: 0, g: 0, b: 1))
                r.write(px, atDocument: p)
            }
        }
        s.commit("Brush")
    }

    // MARK: History

    @Test func repeatedStrokesLeaveTheEditMenuAndEditedDotAlone() {
        let (s, ids) = makeSession()
        #expect(invalidates({ _ = s.historySummary; _ = s.isDirty }) { paint(s, ids[0]) },
                "the first edit enables Undo and sets the edited dot")
        #expect(s.isDirty)
        #expect(s.historySummary.undoName == "Brush")
        #expect(!invalidates({ _ = s.historySummary; _ = s.isDirty }) { paint(s, ids[0]) },
                "another stroke changes neither the Undo title nor the edited dot")
        #expect(invalidates({ _ = s.historyRevision }) { paint(s, ids[0]) }, "the History panel still sees each step")
    }

    @Test func dirtyFollowsTheSavedHistoryEntry() {
        let (s, ids) = makeSession()
        #expect(!s.isDirty)
        paint(s, ids[0])
        s.markSavedAtCurrentState()
        #expect(!s.isDirty)
        paint(s, ids[0])
        #expect(s.isDirty)
        s.undo()
        #expect(!s.isDirty, "undoing back to the saved state clears the edited dot")
        s.redo()
        #expect(s.isDirty)
        #expect(s.historySummary.canRedo == false && s.historySummary.canUndo)
    }

    // MARK: Properties

    @Test func propertiesIgnoreCommitsTheyDontShow() {
        let (s, ids) = makeSession()
        let read: @MainActor () -> Void = { _ = s.layerRows.properties }
        #expect(!invalidates(read) { s.setVisibility(ids[1], false) }, "another layer's visibility")
        #expect(!invalidates(read) { s.setOpacity(ids[0], 0.5, commit: true) }, "opacity isn't shown in Properties")
        #expect(!invalidates(read) { paint(s, ids[1]) }, "a stroke on another layer")
        #expect(!invalidates(read) { paint(s, ids[0]) }, "a stroke inside the active layer's bounds")
        #expect(invalidates(read) { s.selectLayer(ids[2]) })
        #expect(s.layerRows.properties.layerID == ids[2])
        #expect(s.layerRows.activeLayer?.id == ids[2])
    }

    /// Bounds are measured off the main thread; Properties changes only when the shown bounds do.
    @Test func propertiesFollowTheActiveLayersBounds() async {
        let (s, ids) = makeSession()
        #expect(s.layerRows.properties.content == .pixels(.measuring), "nothing is measured without a Properties panel")
        s.layerRows.boundsViewer(true, doc: s.document)
        let first = PropertiesState.Content.pixels(.bounds(IntRect(x: 0, y: 40, width: 64, height: 64)))
        #expect(await eventually { s.layerRows.properties.content == first })
        paint(s, ids[0], at: IntPoint(x: 200, y: 300))
        #expect(s.layerRows.properties.content == first, "the old bounds stay up while measuring")
        let grown = PropertiesState.Content.pixels(.bounds(IntRect(x: 0, y: 40, width: 208, height: 268)))
        #expect(await eventually { s.layerRows.properties.content == grown })
        s.selectLayer(ids[1])
        #expect(await eventually { s.layerRows.properties.content == .pixels(.bounds(IntRect(x: 100, y: 40, width: 64, height: 64))) })
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func propertiesShowTheDocumentWithoutAnActiveLayer() {
        let (s, _) = makeSession()
        s.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] }
        #expect(s.layerRows.properties.layerID == nil)
        #expect(s.layerRows.properties.content == .document(layerCount: s.document.allLayers.count))
    }

    // MARK: View

    @Test func zoomingLeavesTheViewMenuAloneUntilALimit() {
        let (s, _) = makeSession()
        var v = s.viewport
        v.zoom = 0.5
        s.viewport = v
        let read: @MainActor () -> Void = { _ = s.viewLimits }
        #expect(!invalidates(read) { for z in stride(from: 0.5, to: 4, by: 0.1) { v.zoom = z; s.viewport = v } },
                "zoom animation frames change viewSummary.zoom, not the menu's limits")
        #expect(s.viewSummary.zoom > 3.8)
        #expect(invalidates(read) { v.zoom = Viewport.maxZoom; s.viewport = v })
        #expect(s.viewLimits.canZoomIn == false)
    }

    // MARK: Menus

    @Test func undoMenuTitlesNameTheActionWithoutARebuild() {
        _ = NSApplication.shared
        let saved = NSApp.mainMenu
        let main = NSMenu(), edit = NSMenu(title: "Edit")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        let undo = NSMenuItem(title: "Undo", action: nil, keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: nil, keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(undo)
        edit.addItem(redo)
        NSApp.mainMenu = main
        let (base, ids) = makeSession()
        let s = AppModel.shared.adopt(base.document, name: "Titles")
        AppModel.shared.activeSession = s
        defer { AppModel.shared.close(s); NSApp.mainMenu = saved }

        let read: @MainActor () -> Void = { _ = s.undoRedo }
        #expect(invalidates(read) { s.setVisibility(ids[1], false) }, "the first edit enables Undo")
        UndoMenuTitles.apply()
        #expect(undo.title == "Undo Hide Layer")
        #expect(!invalidates(read) { s.setOpacity(ids[1], 0.5, commit: true) }, "a new action name doesn't touch the SwiftUI commands")
        UndoMenuTitles.apply()
        #expect(undo.title == "Undo Opacity")
        #expect(redo.title == "Redo")
        s.undo()
        UndoMenuTitles.apply()
        #expect(undo.title == "Undo Hide Layer")
        #expect(redo.title == "Redo Opacity")
    }

    @Test func layerStyleFactsChangeOnlyWithStyles() {
        let (s, ids) = makeSession()
        let read: @MainActor () -> Void = { _ = s.menuFacts }
        #expect(!invalidates(read) { paint(s, ids[0]) }, "painting doesn't touch the menu bar")
        #expect(!invalidates(read) { s.setVisibility(ids[1], false) })
        #expect(s.menuFacts.style.hasStyledLayers == false)
        #expect(s.menuFacts.pixelFormat == s.document.pixelFormat)
        s.perform("Add Style") { d in d.updateLayer(ids[0]) { $0.style = LayerStyle() } }
        #expect(s.menuFacts.style.activeHasStyle)
        #expect(s.menuFacts.style.hasStyledLayers)
        #expect(s.menuFacts.style.selectionHasStyle)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var value: Bool { lock.withLock { fired } }
    func set() { lock.withLock { fired = true } }
}
