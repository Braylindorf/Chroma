import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// Delete-key layer removal, lock/unlock, guide locking, recents removal and saved New Document templates.
@MainActor
@Suite(.serialized) struct StartAndLayerShortcutTests {
    let app = AppModel()

    func makeSession() -> EditorSession {
        app.openWindow = nil
        return app.createDocument(NewDocumentSpec(name: "Shortcuts", size: IntSize(width: 200, height: 120)))
    }

    @Test func deleteKeyWithoutSelectionDeletesTheSelectedLayer() {
        let s = makeSession()
        s.newLayer()
        let added = s.document.activeLayerID
        #expect(s.document.layers.count == 2)
        #expect(s.deleteSelectedPixelsIfPossible())
        #expect(s.document.layers.count == 1)
        #expect(s.document.layer(added!) == nil)
        // The last layer stays: a document needs one.
        #expect(!s.deleteSelectedPixelsIfPossible())
        #expect(s.document.layers.count == 1)
        s.undo()
        #expect(s.document.layers.count == 2)
    }

    @Test func deleteKeyWithSelectionClearsPixelsAndKeepsTheLayer() {
        let s = makeSession()
        s.newLayer()
        s.perform("Select") { $0.selection = Selection(rect: IntRect(x: 0, y: 0, width: 10, height: 10), canvas: $0.size) }
        #expect(s.deleteSelectedPixelsIfPossible())
        #expect(s.document.layers.count == 2)
    }

    @Test func deleteKeyDropsAPendingMoveOfTheDeletedLayer() {
        let s = makeSession()
        let box = Layer.pixels("Box", buffer: PixelBuffer(width: 20, height: 20, fill: .black), at: IntPoint(x: 10, y: 10))
        s.addLayer(box, name: "Add")
        let id = box.id
        s.setActiveTool(.move)
        let move = s.activeTool
        move.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 15)), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 30)), s)
        #expect(s.deleteSelectedPixelsIfPossible())
        move.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 30)), s)
        #expect(s.document.layer(id) == nil)
        #expect(s.document.layers.count == 1)
    }

    @Test func locksToggleOnAndOff() {
        let s = makeSession()
        let bg = s.document.activeLayerID!
        #expect(s.document.layer(bg)?.locks.isEmpty == false)   // Background starts position-locked
        s.setLocks(bg, [])
        #expect(s.document.layer(bg)?.locks.isEmpty == true)
        #expect(s.history.entries.last?.name == "Unlock Layer")
        s.setLocks(bg, .all)
        #expect(s.document.layer(bg)?.locks == .all)
        #expect(s.history.entries.last?.name == "Lock Layer")
    }

    @Test func guidesDeleteIndividuallyAndLock() {
        let s = makeSession()
        s.addGuide(.vertical, at: 40)
        s.addGuide(.horizontal, at: 60)
        let first = s.document.guides[0].id
        s.removeGuide(first)
        #expect(s.document.guides.count == 1)
        #expect(s.document.guides[0].orientation == .horizontal)
        s.guidesLocked = true
        s.undo()
        #expect(s.document.guides.count == 2)
    }

    @Test func templatesSaveRenameAndRemove() {
        let store = DocumentTemplates(defaults: TestDefaults.make("templates"))
        let t = store.add(DocumentTemplate(name: "  Poster  ", width: 5400, height: 7200, resolution: 300,
                                           bitDepth: .sixteen, colorProfile: .displayP3, background: .transparent))
        #expect(store.saved.count == 1)
        #expect(t.name == "Poster")
        store.rename(t.id, to: "   ")
        #expect(store.saved[0].name == "Poster")   // empty names are refused
        store.rename(t.id, to: "Gallery Poster")
        #expect(store.saved[0].name == "Gallery Poster")
        // Persisted: a second store on the same defaults reads it back.
        let defaults = TestDefaults.make("templates-reload")
        let a = DocumentTemplates(defaults: defaults)
        a.add(t)
        let b = DocumentTemplates(defaults: defaults)
        #expect(b.saved.count == 1)
        #expect(b.saved[0].pixelFormat == .rgba16u)
        #expect(b.saved[0].background == .transparent)
        store.remove(t.id)
        #expect(store.saved.isEmpty)
    }

    @Test func builtInCategoriesHaveTemplates() {
        for c in TemplateCategory.allCases where c != .saved {
            #expect(!c.builtIns.isEmpty, "\(c.title) has no templates")
            for t in c.builtIns { #expect(t.width > 0 && t.height > 0 && t.resolution > 0) }
        }
        #expect(TemplateCategory.saved.builtIns.isEmpty)
    }

    /// The canvas fills a new document with its opaque background until the first frame is on screen.
    @Test func newDocumentsCarryTheirOpeningFill() throws {
        let app = AppModel()
        let white = app.createDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8)))
        #expect(white.openingFill?.components?.prefix(3).allSatisfy { $0 == 1 } == true)
        let clear = app.createDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), background: .transparent))
        #expect(clear.openingFill == nil)
        let paper = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 8, height: 8), colorMode: .cmyk),
                                              profile: .generic())
        #expect(paper.openingFill?.components?.prefix(3).allSatisfy { $0 > 0.98 } == true)
    }
}
