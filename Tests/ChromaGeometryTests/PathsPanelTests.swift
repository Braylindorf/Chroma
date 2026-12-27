import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Observation
import Testing

/// The Paths panel through a real `EditorSession`: the dock entry and layout migration, the row model and its
/// observation cost, the AppKit list (clicks, rename/save, drag reorder, keys), the footer commands in every
/// color mode and depth with their gates, the panel menu and dialogs, and commands interleaved with edits.
@MainActor
@Suite(.serialized) struct PathsPanelTests {
    // MARK: Fixtures

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight, size: IntSize = IntSize(width: 64, height: 48)) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let s = app.createDocument(NewDocumentSpec(size: size, background: .white, colorMode: mode, bitDepth: depth))
        s.viewSize = CGSize(width: 800, height: 600)
        return s
    }

    /// A closed square subpath from (x0, y0) to (x1, y1).
    private func square(_ name: String, _ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> VectorPath {
        let pts = [CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y0), CGPoint(x: x1, y: y1), CGPoint(x: x0, y: y1)]
        return VectorPath(name: name, subpaths: [Subpath(anchors: pts.map { PathAnchor($0) }, isClosed: true)])
    }

    /// Puts saved paths and a Work Path in the document (as the Pen tools will), one history step.
    @discardableResult
    private func addPaths(_ s: EditorSession, saved: [VectorPath], work: VectorPath? = nil, active: UUID? = nil) -> [UUID] {
        s.perform("Pen") { d in
            d.paths = saved
            d.workPath = work
            d.activePathID = active
        }
        return saved.map(\.id) + (work.map { [$0.id] } ?? [])
    }

    /// The rows draw their own selection, and the table has to know it for assistive apps.
    @Test func assistiveAppsHearThePathsAndTheActiveOne() throws {
        let s = makeSession()
        let ids = addPaths(s, saved: [square("Left", 1, 1, 9, 9), square("Right", 20, 1, 29, 9)], work: square("Work Path", 2, 2, 8, 8))
        s.selectPath(ids[1])
        let (list, w) = hostList(s)
        defer { w.close() }
        let table = try #require(list.view?.table)
        #expect(TableAccessibility(table).rows.map(\.name) == ["Left", "Right", "Work Path, unsaved"])
        #expect(TableAccessibility(table).selected == ["Right"] && TableAccessibility(table).selectedCount == 1)
        for index in [0, 2] {
            s.movePath(ids[1], to: index)
            #expect(TableAccessibility(table).selected == ["Right"], "moved to \(index)")
        }
        s.deletePath(ids[0])
        #expect(TableAccessibility(table).selected == [s.document.activePath?.name].compactMap(\.self), "the rows moved up")
        let actions = try #require(cell(list, ids[2])?.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Select", "Rename"])
        #expect(actions[0].handler?() == true && s.document.activePathID == ids[2])
        #expect(TableAccessibility(table).selected == ["Work Path, unsaved"])
        table.deselectAll(nil)
        #expect(TableAccessibility(table).selected == ["Work Path, unsaved"], "only the document changes it")
        s.selectPath(nil)
        #expect(TableAccessibility(table).selectedCount == 0)
        s.selectPath(ids[1])
        #expect(actions[1].handler?() == true && list.renaming == ids[2])
    }

    private func pixel(_ s: EditorSession, _ x: Int, _ y: Int) throws -> SIMD4<Float> {
        let raster = try #require(s.document.activeLayer?.raster)
        return raster.pixel(atDocument: IntPoint(x: x, y: y))
    }

    private func hostList(_ s: EditorSession) -> (PathsListController, NSWindow) {
        let list = PathsListController(session: s)
        let view = list.makeView()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
        view.layoutSubtreeIfNeeded()
        return (list, window)
    }

    private func cell(_ list: PathsListController, _ id: UUID) -> PathRowCell? {
        guard let row = list.items.firstIndex(of: id) else { return nil }
        return list.view?.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PathRowCell
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint, _ w: NSWindow, clicks: Int = 1, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// A point in window coordinates in `id`'s row, `x` points from its left edge (nil id: below the rows).
    private func point(_ list: PathsListController, _ id: UUID?, x: CGFloat = 120) -> NSPoint {
        let table = list.view!.table
        guard let id, let row = list.items.firstIndex(of: id) else {
            let bottom = list.items.isEmpty ? 0 : table.rect(ofRow: list.items.count - 1).maxY
            return table.convert(NSPoint(x: x, y: bottom + 30), to: nil)
        }
        let r = table.rect(ofRow: row)
        return table.convert(NSPoint(x: r.minX + x, y: r.midY), to: nil)
    }

    private func click(_ list: PathsListController, _ id: UUID?, _ w: NSWindow, x: CGFloat = 120, clicks: Int = 1,
                       _ mods: NSEvent.ModifierFlags = []) {
        let p = point(list, id, x: x)
        for c in 1...clicks {
            list.mouseDown(mouse(.leftMouseDown, p, w, clicks: c, mods))
            list.mouseUp(mouse(.leftMouseUp, p, w, clicks: c, mods))
        }
    }

    private func key(_ special: Int, code: UInt16) -> NSEvent {
        let c = String(Character(UnicodeScalar(UInt32(special))!))
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!
    }

    // MARK: Dock and Window menu

    @Test func pathsIsALayersTabAndInTheWindowMenu() throws {
        #expect(PanelKind.paths.rawValue == "paths")
        #expect(PanelKind.paths.title == "Paths")
        #expect(NSImage(systemSymbolName: PanelKind.paths.symbol, accessibilityDescription: nil) != nil)
        let layers = try #require(WorkspaceLayout.defaultGroups.first { $0.id == "layers" })
        #expect(layers.panels == ["layers", "paths"])
        #expect(layers.selected == "layers")

        let layout = WorkspaceLayout(defaults: TestDefaults.make("paths.window"))
        layout.toggle(.paths)
        #expect(!layout.isVisible(.paths), "Window ▸ Paths hides it")
        layout.toggle(.paths)
        let group = try #require(layout.groups.first { $0.panels.contains("paths") })
        #expect(layout.isVisible(.paths) && group.selected == "paths", "and shows its tab")
    }

    @Test func savedLayoutsGainPathsBesideLayersWithoutLosingTheirArrangement() throws {
        let defaults = TestDefaults.make("paths.migration")
        // A saved v2 layout from before Paths: Layers moved into the Properties group, a custom order, one hidden panel.
        let stored = WorkspaceLayout.Stored(groups: [
            DockGroup(id: "color", panels: ["color", "swatches", "gradients", "patterns"], selected: "swatches", collapsed: false, weight: 0.8),
            DockGroup(id: "properties", panels: ["adjustments", "layers", "properties"], selected: "layers", collapsed: true, weight: 1.2),
            DockGroup(id: "history", panels: ["history", "navigator", "histogram", "info"], selected: "info", collapsed: false, weight: 0.9),
        ], hidden: ["navigator"], width: 300)
        defaults.set(try JSONEncoder().encode(stored), forKey: WorkspaceLayout.key)

        let layout = WorkspaceLayout(defaults: defaults)
        let props = try #require(layout.groups.first { $0.id == "properties" })
        #expect(props.panels == ["adjustments", "layers", "paths", "properties"])
        #expect(props.selected == "layers" && props.collapsed)
        #expect(layout.groups.map(\.id) == ["color", "properties", "history"])
        #expect(layout.hiddenPanels == ["navigator"])
        #expect(layout.dockWidth == 300)
        #expect(Set(layout.groups.flatMap(\.panels)) == Set(PanelKind.allCases.map(\.rawValue)))
    }

    // MARK: Row model

    @Test func rowsListSavedPathsThenTheWorkPath() {
        let s = makeSession()
        #expect(s.pathRows.rows.isEmpty)
        #expect(s.pathRows.summary == PathsSummary())
        let a = square("Path 1", 2, 2, 10, 10), b = square("Path 2", 4, 4, 20, 20), w = square("Work Path", 1, 1, 5, 5)
        addPaths(s, saved: [a, b], work: w, active: w.id)
        #expect(s.pathRows.rows.map(\.id) == [a.id, b.id, w.id])
        #expect(s.pathRows.rows.map(\.isWorkPath) == [false, false, true])
        let sum = s.pathRows.summary
        #expect(sum.activeID == w.id && sum.activeIsWorkPath && sum.activeHasAnchors && sum.hasWorkPath && sum.savedCount == 2)
        s.undo()
        #expect(s.pathRows.rows.isEmpty, "undo refreshes the rows")
        s.redo()
        #expect(s.pathRows.rows.count == 3)
    }

    @Test func pixelCommitsDontTouchThePathsModel() throws {
        let s = makeSession()
        addPaths(s, saved: [square("Path 1", 2, 2, 10, 10)])
        var notified = 0
        let token = s.pathRows.addListener { _ in notified += 1 }
        defer { s.pathRows.removeListener(token) }
        let summaryChanged = PathsFlag()
        withObservationTracking({ _ = s.pathRows.summary }, onChange: { summaryChanged.set() })
        s.fillSelection(with: RGBA(r: 1, g: 0, b: 0))
        s.newLayer()
        s.undo()
        #expect(notified == 0, "the list hears nothing about strokes and layer edits")
        #expect(!summaryChanged.value, "the footer doesn't re-render")
        s.selectPath(s.pathRows.rows[0].id)
        #expect(notified == 1 && summaryChanged.value)
    }

    @Test func unchangedPathsCostOneComparisonPerCommit() {
        let s = makeSession()
        // 20 paths of 5,000 anchors each: comparing them element by element would take milliseconds.
        let big = (0..<20).map { i in
            VectorPath(name: "P\(i)", subpaths: [Subpath(anchors: (0..<5_000).map { PathAnchor(CGPoint(x: Double($0 % 60), y: Double(i))) })])
        }
        addPaths(s, saved: big, work: big[0].applying(.identity), active: big[3].id)
        let doc = s.document
        let start = ContinuousClock.now
        for _ in 0..<1_000 { s.pathRows.update(from: doc) }
        let perCall = (ContinuousClock.now - start) / 1_000
        #expect(perCall < .microseconds(20), "update with unchanged paths took \(perCall)")
    }

    // MARK: List

    @Test func clickSelectsEmptySpaceDeselectsAndTheActiveRowIsTinted() throws {
        let s = makeSession()
        let a = square("Path 1", 2, 2, 10, 10), w = square("Work Path", 1, 1, 5, 5)
        addPaths(s, saved: [a], work: w)
        let (list, window) = hostList(s)
        defer { window.close() }
        #expect(list.items == [a.id, w.id])
        let history = s.history.entries.count
        click(list, a.id, window)
        #expect(s.document.activePathID == a.id)
        #expect(cell(list, a.id)?.fillKind == .active)
        #expect(cell(list, w.id)?.fillKind == LayerListRowBase.Fill.none)
        click(list, nil, window)
        #expect(s.document.activePathID == nil)
        #expect(cell(list, a.id)?.fillKind == LayerListRowBase.Fill.none)
        #expect(s.history.entries.count == history, "selecting a path isn't a history step")
    }

    @Test func workPathNameIsItalicAndThumbnailsFollowTheCanvasAspect() throws {
        let s = makeSession(size: IntSize(width: 200, height: 100))
        let a = square("Path 1", 2, 2, 10, 10), w = square("Work Path", 1, 1, 5, 5)
        addPaths(s, saved: [a], work: w)
        let (list, window) = hostList(s)
        defer { window.close() }
        let font = try #require(cell(list, w.id)?.subviews.compactMap { $0 as? NSTextField }.first?.font)
        #expect(NSFontManager.shared.traits(of: font).contains(.italicFontMask))
        let savedFont = try #require(cell(list, a.id)?.subviews.compactMap { $0 as? NSTextField }.first?.font)
        #expect(!NSFontManager.shared.traits(of: savedFont).contains(.italicFontMask))
        let plate = try #require(cell(list, a.id)?.thumb.plateRect)
        #expect(abs(plate.width / plate.height - 2) < 0.1)
    }

    @Test func doubleClickRenamesASavedPathInOneStepAndEscapeCancels() throws {
        let s = makeSession()
        let a = square("Path 1", 2, 2, 10, 10)
        addPaths(s, saved: [a], active: a.id)
        let (list, window) = hostList(s)
        defer { window.close() }
        click(list, a.id, window, clicks: 2)
        #expect(list.renaming == a.id)
        let field = try #require(list.renameCell?.renameField)
        #expect(field.stringValue == "Path 1")
        field.stringValue = "Outline"
        list.finishRename(a.id, field.stringValue)
        #expect(s.document.paths[0].name == "Outline")
        #expect(s.history.current.name == "Rename Path")
        let steps = s.history.entries.count

        list.beginRename(a.id)
        list.finishRename(a.id, nil)
        #expect(s.document.paths[0].name == "Outline")
        list.beginRename(a.id)
        list.finishRename(a.id, "   ")
        #expect(s.document.paths[0].name == "Outline", "an empty name keeps the old one")
        #expect(s.history.entries.count == steps)
    }

    @Test func renamingTheWorkPathSavesIt() throws {
        let s = makeSession()
        let old = square("Path 1", 2, 2, 10, 10), w = square("Work Path", 1, 1, 30, 30)
        addPaths(s, saved: [old], work: w, active: w.id)
        let (list, window) = hostList(s)
        defer { window.close() }
        click(list, w.id, window, clicks: 2)
        let field = try #require(list.renameCell?.renameField)
        #expect(field.stringValue == "Path 2", "Save Path suggests the next name")
        list.finishRename(w.id, field.stringValue)
        #expect(s.document.workPath == nil)
        #expect(s.document.paths.map(\.name) == ["Path 1", "Path 2"])
        #expect(s.document.paths[1].subpaths == w.subpaths)
        #expect(s.document.activePathID == w.id)
        #expect(s.history.current.name == "Save Path")
        #expect(list.items == [old.id, w.id])
        let font = try #require(cell(list, w.id)?.subviews.compactMap { $0 as? NSTextField }.first?.font)
        #expect(!NSFontManager.shared.traits(of: font).contains(.italicFontMask), "a saved path isn't italic")
        s.undo()
        #expect(s.document.workPath?.id == w.id && s.document.paths.count == 1)
    }

    @Test func deletingTheRowBeingRenamedEndsTheRename() throws {
        let s = makeSession()
        let a = square("Path 1", 2, 2, 10, 10), b = square("Path 2", 2, 2, 12, 12)
        addPaths(s, saved: [a, b], active: a.id)
        let (list, window) = hostList(s)
        defer { window.close() }
        list.beginRename(a.id)
        s.deletePath(a.id)
        #expect(list.renaming == nil)
        #expect(list.items == [b.id])
        list.finishRename(a.id, "Ghost")
        #expect(s.document.paths.map(\.name) == ["Path 2"])
    }

    @Test func dragReordersSavedPathsAndTheWorkPathStaysLast() throws {
        let s = makeSession()
        let a = square("A", 1, 1, 5, 5), b = square("B", 1, 1, 6, 6), c = square("C", 1, 1, 7, 7), w = square("Work Path", 1, 1, 8, 8)
        addPaths(s, saved: [a, b, c], work: w)
        let (list, window) = hostList(s)
        defer { window.close() }
        let table = try #require(list.view?.table)
        func top(of id: UUID) -> NSPoint { let r = table.rect(ofRow: list.items.firstIndex(of: id)!); return NSPoint(x: 100, y: r.minY + 4) }
        func bottom(of id: UUID) -> NSPoint { let r = table.rect(ofRow: list.items.firstIndex(of: id)!); return NSPoint(x: 100, y: r.maxY - 4) }

        #expect(list.prepareDrag(w.id) == nil, "the Work Path doesn't drag")
        _ = try #require(list.prepareDrag(c.id))
        #expect(list.performDrop(at: top(of: a.id)))
        list.endDrag()
        #expect(s.document.paths.map(\.name) == ["C", "A", "B"])
        #expect(s.history.current.name == "Reorder Paths")

        _ = list.prepareDrag(c.id)
        #expect(list.performDrop(at: top(of: w.id)), "dropping on the Work Path means after the last saved path")
        list.endDrag()
        #expect(s.document.paths.map(\.name) == ["A", "B", "C"])
        #expect(list.items.last == w.id)

        _ = list.prepareDrag(b.id)
        #expect(list.dropTarget(at: bottom(of: a.id)) == nil, "a drop that changes nothing is refused")
        #expect(!list.performDrop(at: top(of: c.id)))
        list.endDrag()
        let steps = s.history.entries.count
        #expect(s.document.paths.map(\.name) == ["A", "B", "C"])
        s.undo()
        #expect(s.document.paths.map(\.name) == ["C", "A", "B"])
        #expect(s.history.entries.count == steps)
    }

    @Test func keysSelectRenameDeleteAndDeselect() throws {
        let s = makeSession()
        let a = square("A", 1, 1, 5, 5), b = square("B", 1, 1, 6, 6)
        addPaths(s, saved: [a, b])
        let (list, window) = hostList(s)
        defer { window.close() }
        #expect(list.keyDown(key(NSDownArrowFunctionKey, code: 125)))
        #expect(s.document.activePathID == a.id)
        #expect(list.keyDown(key(NSDownArrowFunctionKey, code: 125)))
        #expect(s.document.activePathID == b.id)
        #expect(list.keyDown(key(NSUpArrowFunctionKey, code: 126)))
        #expect(s.document.activePathID == a.id)
        #expect(list.keyDown(key(0x1B, code: 53)))
        #expect(s.document.activePathID == nil, "Escape deselects")
        #expect(list.keyDown(key(NSUpArrowFunctionKey, code: 126)))
        #expect(s.document.activePathID == b.id, "↑ with nothing selected picks the last row")
        #expect(list.keyDown(key(NSDeleteCharacter, code: 51)))
        #expect(s.document.paths.map(\.name) == ["A"])
        #expect(s.document.activePathID == nil)
        s.selectPath(a.id)
        #expect(list.keyDown(key(0x0D, code: 36)))
        #expect(list.renaming == a.id)
        #expect(!list.keyDown(key(NSDownArrowFunctionKey, code: 125)), "keys go to the field while renaming")
    }

    @Test func commandClickOnAThumbnailLoadsTheSelection() throws {
        let s = makeSession()
        let a = square("A", 10, 10, 30, 30), b = square("B", 20, 20, 40, 40)
        addPaths(s, saved: [a, b])
        let (list, window) = hostList(s)
        defer { window.close() }
        let thumbX = (cell(list, a.id)?.thumb.frame.midX)!
        click(list, a.id, window, x: thumbX, [.command])
        #expect(s.document.activePathID == a.id)
        var sel = try #require(s.document.selection)
        #expect(sel.bounds == IntRect(x: 10, y: 10, width: 20, height: 20))
        click(list, b.id, window, x: thumbX, [.command, .shift])
        sel = try #require(s.document.selection)
        #expect(sel.bounds == IntRect(x: 10, y: 10, width: 30, height: 30), "⇧ adds")
        click(list, a.id, window, x: thumbX, [.command, .option])
        sel = try #require(s.document.selection)
        #expect(sel.coverage(15, 15) == 0 && sel.coverage(35, 35) == 1, "⌥ subtracts")
        click(list, b.id, window, x: 200)
        #expect(s.document.selection == sel, "a plain click on the name only selects the path")
    }

    // MARK: Footer commands, every mode and depth

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight),
                      (.grayscale, .sixteen), (.lab, .eight), (.bitmap, .one)])
    func fillAndStrokePaintInsideThePathOnly(_ mode: ColorMode, _ depth: BitDepth) throws {
        let s = makeSession(mode: mode, depth: depth)
        #expect(s.pixelEditProblem == nil)
        s.app.foregroundColor = RGBA(r: 0, g: 0, b: 0)
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        #expect(s.pathAvailability.fill == nil)
        let steps = s.history.entries.count
        s.fillActivePathWithForeground()
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Fill Path")
        #expect(try pixel(s, 20, 20).x < 0.01, "inside is filled")
        #expect(try pixel(s, 5, 5).x > 0.99, "outside is untouched")
        #expect(try pixel(s, 40, 20).x > 0.99)
        s.undo()
        #expect(try pixel(s, 20, 20).x > 0.99)

        s.app.toolOptions.paint.brush.diameter = 4
        s.strokeActivePath()
        #expect(s.history.current.name == "Stroke Path")
        #expect(try pixel(s, 10, 20).x < 0.5, "the outline is painted")
        #expect(try pixel(s, 20, 20).x > 0.99, "the inside isn't")
    }

    @Test func thirtyTwoBitFillKeepsFullPrecision() throws {
        let s = makeSession(depth: .thirtyTwo)
        let value: Float = 0.123_456_7
        s.app.foregroundColor = RGBA(r: value, g: value, b: value)
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        s.fillActivePathWithForeground()
        let px = try pixel(s, 20, 20)
        #expect(abs(px.x - value) < 1e-6, "no Float16 round trip (\(px.x))")
    }

    @Test func loadAsSelectionUsesNonzeroWindingFeatherAndModes() throws {
        let s = makeSession()
        // Two overlapping squares in one path: nonzero winding keeps the overlap selected.
        var p = square("A", 4, 4, 24, 24)
        p.subpaths += square("", 14, 14, 34, 34).subpaths
        addPaths(s, saved: [p], active: p.id)
        s.loadActivePathAsSelection()
        var sel = try #require(s.document.selection)
        #expect(sel.coverage(19, 19) == 1 && sel.coverage(6, 6) == 1 && sel.coverage(30, 30) == 1)
        #expect(s.history.current.name == "Make Selection")

        s.loadActivePathAsSelection(mode: .replace, feather: 3, antiAlias: true)
        sel = try #require(s.document.selection)
        #expect(sel.coverage(4, 10) > 0 && sel.coverage(4, 10) < 1, "feathered edge")

        let q = square("B", 20, 0, 40, 10)
        addPaths(s, saved: [p, q], active: q.id)
        s.setSelection(Selection(rect: IntRect(x: 0, y: 0, width: 30, height: 30), canvas: s.document.size), name: "Marquee")
        s.loadActivePathAsSelection(mode: .intersect)
        sel = try #require(s.document.selection)
        #expect(sel.bounds == IntRect(x: 20, y: 0, width: 10, height: 10))
    }

    @Test func makeWorkPathTracesTheSelectionAndReplacesIt() throws {
        let s = makeSession()
        #expect(s.pathAvailability.makeWorkPath != nil)
        s.setSelection(Selection(rect: IntRect(x: 8, y: 6, width: 20, height: 14), canvas: s.document.size), name: "Marquee")
        #expect(s.pathAvailability.makeWorkPath == nil)
        s.makeWorkPathFromSelection()
        let work = try #require(s.document.workPath)
        #expect(work.name == "Work Path")
        #expect(s.document.activePathID == work.id)
        #expect(s.document.selection == nil)
        #expect(s.history.current.name == "Make Work Path")
        let box = work.cgPath.boundingBoxOfPath
        #expect(abs(box.minX - 8) < 1 && abs(box.maxX - 28) < 1 && abs(box.minY - 6) < 1 && abs(box.maxY - 20) < 1)
        #expect(work.subpaths.count == 1 && work.subpaths[0].anchors.count <= 8, "a rectangle simplifies to its corners")
        // Round trip: the work path loads back as the same rectangle.
        s.loadActivePathAsSelection()
        #expect(s.document.selection?.bounds == IntRect(x: 8, y: 6, width: 20, height: 14))
        s.undo()
        s.undo()
        #expect(s.document.workPath == nil && s.document.selection != nil, "undo brings the selection back")
    }

    @Test func newDuplicateAndDeleteEachTakeOneStep() throws {
        let s = makeSession()
        s.newPath()
        #expect(s.document.paths.map(\.name) == ["Path 1"])
        #expect(s.pathAvailability.needsPath == "“Path 1” has no anchor points.")
        #expect(s.pathAvailability.fill != nil && s.pathAvailability.makeSelection != nil)
        s.newPath()
        #expect(s.document.paths.map(\.name) == ["Path 1", "Path 2"])
        s.duplicateActivePath()
        #expect(s.document.paths.map(\.name) == ["Path 1", "Path 2", "Path 2 copy"])
        #expect(s.document.activePathID == s.document.paths[2].id)
        #expect(s.history.current.name == "Duplicate Path")
        s.deleteActivePath()
        #expect(s.document.paths.count == 2 && s.document.activePathID == nil)
        #expect(s.history.current.name == "Delete Path")
        s.deleteActivePath()
        #expect(s.document.paths.count == 2, "nothing selected: nothing deleted")
        #expect(s.statusMessage == "Select a path to delete.")
    }

    // MARK: Gates

    @Test func gatesExplainAndDispatchRefuses() throws {
        let s = makeSession()
        #expect(s.pathAvailability.fill == "Select a path in the Paths panel first.")
        #expect(s.pathAvailability.vectorMask != nil)
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)

        // An adjustment layer active: fill and stroke need a pixel layer; Load as Selection still works.
        s.addAdjustmentLayer(.invert)
        #expect(s.pathAvailability.fill?.contains("isn't a pixel layer") == true)
        #expect(s.pathAvailability.stroke(with: .brush)?.contains("isn't a pixel layer") == true)
        #expect(s.pathAvailability.makeSelection == nil)
        let steps = s.history.entries.count
        s.fillActivePathWithForeground()
        #expect(s.history.entries.count == steps, "dispatch refuses")
        #expect(s.statusMessage?.contains("isn't a pixel layer") == true)

        // Locked pixel layer.
        s.newLayer()
        let id = try #require(s.document.activeLayerID)
        s.setLocks(id, .all)
        #expect(s.pathAvailability.fill?.contains("is locked") == true)
        s.strokeActivePath()
        #expect(s.statusMessage?.contains("is locked") == true)
    }

    @Test func nativeCMYKKeepsGeometryCommandsAndGatesPainting() throws {
        let s = try AnnotationToolTests.cmykSession()
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        #expect(s.pathAvailability.fill == "Fill Path is unavailable for native CMYK plates.")
        #expect(s.pathAvailability.stroke(with: .brush) == "Stroke Path is unavailable for native CMYK plates.")
        #expect(s.pathAvailability.strokeDialog != nil)
        let steps = s.history.entries.count
        s.fillActivePathWithForeground()
        s.strokeActivePath()
        s.openPathDialog(.fill)
        #expect(s.history.entries.count == steps)
        #expect(s.activeDialog == nil)
        #expect(s.statusMessage == "Fill Path is unavailable for native CMYK plates.")
        // The engine refuses too, even when called directly.
        s.fillPath(color: .black, opacity: 1, blendMode: .normal)
        #expect(s.history.entries.count == steps)

        #expect(s.pathAvailability.makeSelection == nil)
        s.loadActivePathAsSelection()
        #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 20, height: 20))
        s.makeWorkPathFromSelection()
        #expect(s.document.workPath != nil && s.document.selection == nil)
        s.selectPath(p.id)
        s.duplicateActivePath()
        #expect(s.document.paths.count == 2)
    }

    @Test func modeChangeToGrayscaleMidSessionRegatesTheFooter() async throws {
        let s = makeSession()
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        #expect(s.pathAvailability.fill == nil)
        s.convertMode(to: .grayscale, depth: .eight)
        try await waitForDocumentConversion(s)
        #expect(s.document.colorMode == .grayscale)
        #expect(s.pathAvailability.fill == nil, "Grayscale fills through the projected commit path")
        #expect(s.document.paths.map(\.id) == [p.id], "paths survive a mode change")
        #expect(s.pathAvailability.stroke(with: .colorReplacement) != nil, "tool gates apply")
    }

    // MARK: Panel menu and dialogs

    @Test func panelMenuMatchesTheActivePath() throws {
        let s = makeSession()
        var titles = PathsMenu.items(s, rename: { _ in }).map(\.title)
        #expect(titles == ["New Path…", "Rename Path…", "Duplicate Path", "Delete Path", "Make Work Path…", "Make Selection…",
                           "Fill Path…", "Stroke Path…"])
        #expect(PathsMenu.items(s, rename: { _ in }).filter { $0.reason == nil }.map(\.title) == ["New Path…"])
        let w = square("Work Path", 10, 10, 30, 30)
        addPaths(s, saved: [], work: w, active: w.id)
        let items = PathsMenu.items(s, rename: { _ in })
        titles = items.map(\.title)
        #expect(titles.contains("Save Path…") && !titles.contains("Duplicate Path"))
        #expect(items.first { $0.title == "Fill Path…" }?.reason == nil)
        #expect(items.first { $0.title == "Make Work Path…" }?.reason != nil, "no selection")

        var renamed: UUID?
        PathsMenu.items(s, rename: { renamed = $0 }).first { $0.title == "New Path…" }?.action()
        #expect(s.document.paths.map(\.name) == ["Path 1"])
        #expect(renamed == s.document.paths[0].id, "New Path… names the new path inline")

        let menu = PathsMenu.make(s, rename: { _ in })
        #expect(menu.items.filter(\.isSeparatorItem).count == 2)
        #expect(menu.items.first { $0.title == "Fill Path…" }?.isEnabled == false, "the new empty path has no anchors")
    }

    @Test func dialogsOpenOnlyWhenTheirCommandCanRun() throws {
        let s = makeSession()
        s.openPathDialog(.makeSelection)
        #expect(s.activeDialog == nil && s.statusMessage == "Select a path in the Paths panel first.")
        s.openPathDialog(.makeWorkPath)
        #expect(s.activeDialog == nil)
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        for kind in [PathDialogKind.makeSelection, .fill, .stroke] {
            s.openPathDialog(kind)
            #expect(s.activeDialog == .path(kind))
            #expect(s.activeDialog?.id == "path.\(kind.rawValue)")
            s.activeDialog = nil
        }
    }

    @Test func strokeToolFollowsTheActivePaintingTool() {
        let s = makeSession()
        #expect(s.pathStrokeTool == .brush)
        s.setActiveTool(.pencil)
        #expect(s.pathStrokeTool == .pencil)
        s.setActiveTool(.move)
        #expect(s.pathStrokeTool == .brush)
        #expect(PathAvailability.strokeTools.first == .pencil)
        #expect(PathAvailability.strokeTools.allSatisfy { $0.isBuilt })
    }

    @Test func pencilAndEraserStrokes() throws {
        let s = makeSession()
        s.app.foregroundColor = .black
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        s.app.toolOptions.paint.eraser.diameter = 6
        s.strokeActivePath(with: .eraser)
        #expect(try pixel(s, 10, 20).w < 0.01, "the eraser clears along the path")
        #expect(try pixel(s, 20, 20).w > 0.99)
        // Clone Stamp needs a source point, which Stroke Path can't give it.
        s.strokeActivePath(with: .cloneStamp)
        #expect(s.statusMessage?.contains("Clone Stamp") == true)
    }

    // MARK: Interleaving

    @Test func commandsWaitForAPendingBrushStroke() throws {
        let s = makeSession(size: IntSize(width: 128, height: 96))
        s.app.foregroundColor = .black
        let p = square("A", 60, 10, 90, 40)
        addPaths(s, saved: [p], active: p.id)
        s.setActiveTool(.brush)
        s.app.toolOptions.paint.brush.diameter = 6
        let brush = s.activeTool
        brush.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        brush.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        s.fillActivePathWithForeground()
        let names = s.history.entries.suffix(2).map(\.name)
        #expect(names == ["Brush Tool", "Fill Path"], "the released stroke commits first: \(names)")
        #expect(try pixel(s, 20, 10).x < 0.5)
        #expect(try pixel(s, 75, 25).x < 0.01)
        s.undo()
        #expect(try pixel(s, 75, 25).x > 0.99)
        #expect(try pixel(s, 20, 10).x < 0.5, "undo takes back only the fill")
    }

    @Test func deletingTheActiveLayerThenFillingExplains() throws {
        let s = makeSession()
        let p = square("A", 10, 10, 30, 30)
        addPaths(s, saved: [p], active: p.id)
        s.newLayer()
        s.deleteSelectedLayers()
        s.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] }
        #expect(s.pathAvailability.fill == "Select a layer first.")
        let steps = s.history.entries.count
        s.fillActivePathWithForeground()
        #expect(s.history.entries.count == steps)
    }

    @Test func undoOfDeleteRestoresTheRowAndSelection() throws {
        let s = makeSession()
        let a = square("A", 1, 1, 5, 5), b = square("B", 1, 1, 6, 6)
        addPaths(s, saved: [a, b], active: b.id)
        let (list, window) = hostList(s)
        defer { window.close() }
        s.deleteActivePath()
        #expect(list.items == [a.id])
        s.undo()
        #expect(list.items == [a.id, b.id])
        #expect(s.document.activePathID == b.id)
        #expect(cell(list, b.id)?.fillKind == .active)
    }
}

private final class PathsFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}
