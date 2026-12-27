import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// The AppKit Layers list (`LayersListController`): rows follow the row models in place, and clicks, keys,
/// rename and drops do what the SwiftUI list did. The list is hosted in an offscreen window so cells exist.
@MainActor
@Suite(.serialized) struct LayersListTests {
    /// Background, three painted layers (the middle one styled) and an expanded group of two. Top first in the
    /// panel: Group, Inside B, Inside A, Paint 2, Paint 1 (+ Effects, Drop Shadow, Stroke), Paint 0, Background.
    private func makeList() -> (LayersListController, EditorSession, [LayerID], NSWindow) {
        let size = IntSize(width: 512, height: 512)
        var d = Document(size: size, background: .white)
        var ids: [LayerID] = []
        for i in 0..<3 {
            var buf = PixelBuffer(width: 64, height: 64)
            buf.fill(RGBA(r: 1, g: 0, b: 0))
            var l = Layer.pixels("Paint \(i)", buffer: buf, at: IntPoint(x: i * 100, y: 40))
            if i == 1 {
                var st = LayerStyle()
                st.dropShadow = DropShadowEffect()
                st.stroke = StrokeEffect()
                l.style = st
            }
            ids.append(l.id)
            d.layers.append(l)
        }
        let kids = [Layer.pixels("Inside A"), Layer.pixels("Inside B")]
        let group = Layer.group("Group", children: kids)
        d.layers.append(group)
        ids.append(group.id)
        ids.append(contentsOf: kids.map(\.id))
        d.setActiveLayer(ids[0])
        let session = EditorSession(document: d, name: "List", app: AppModel())
        let list = LayersListController(session: session)
        let view = list.makeView()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        view.layoutSubtreeIfNeeded()
        return (list, session, ids, window)
    }

    private func key(_ special: Int, code: UInt16, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
        let c = String(Character(UnicodeScalar(UInt32(special))!))
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                                characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!
    }

    private func cell(_ list: LayersListController, _ id: LayerID) -> LayerRowCell? {
        guard let row = list.items.firstIndex(of: .layer(id)) else { return nil }
        return list.view?.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? LayerRowCell
    }

    private func effectCell(_ list: LayersListController, _ item: LayerListItem) -> EffectRowCell? {
        guard let row = list.items.firstIndex(of: item) else { return nil }
        return list.view?.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? EffectRowCell
    }

    @Test func rowsListLayersThenTheirEffects() {
        let (list, _, ids, w) = makeList()
        defer { w.close() }
        #expect(list.items == [.layer(ids[3]), .layer(ids[5]), .layer(ids[4]), .layer(ids[2]), .layer(ids[1]),
                               .effects(ids[1]), .effect(ids[1], .stroke), .effect(ids[1], .dropShadow), .layer(ids[0]),
                               .layer(list.session.document.layers[0].id)])
        #expect(list.view?.table.numberOfRows == list.items.count)
        list.toggleEffects(ids[1])
        #expect(!list.items.contains(.effects(ids[1])))
        #expect(list.view?.table.numberOfRows == list.items.count)
        list.toggleEffects(ids[1])
        #expect(list.items.contains(.effect(ids[1], .dropShadow)))
    }

    /// The bottom layer's rows end the list, so nothing follows its last effect row.
    @Test func theBottomLayerGainsAnEffectAfterItsLastRow() {
        var d = Document(size: IntSize(width: 64, height: 64), background: .white)
        let id = d.layers[0].id
        d.updateLayer(id) { $0.style = LayerStyle(); $0.style?.stroke = StrokeEffect() }
        let session = EditorSession(document: d, name: "Bottom", app: AppModel())
        let list = LayersListController(session: session)
        let view = list.makeView()
        defer { list.detach() }
        #expect(list.items == [.layer(id), .effects(id), .effect(id, .stroke)])

        session.perform("Drop Shadow") { $0.updateLayer(id) { $0.style?.dropShadow = DropShadowEffect() } }
        #expect(list.items == [.layer(id), .effects(id), .effect(id, .stroke), .effect(id, .dropShadow)])
        #expect(view.table.numberOfRows == 4)

        // Same number of effects, different kinds.
        session.perform("Color Overlay") {
            $0.updateLayer(id) { $0.style?.dropShadow = nil; $0.style?.colorOverlay = ColorOverlayEffect() }
        }
        #expect(Set(list.items) == [.layer(id), .effects(id), .effect(id, .stroke), .effect(id, .colorOverlay)])

        session.undo()
        session.undo()
        #expect(list.items == [.layer(id), .effects(id), .effect(id, .stroke)])
        session.redo()
        #expect(list.items.last == .effect(id, .dropShadow))
    }

    @Test func effectVisibilityTogglesAlignWithParentThumbnail() throws {
        let (list, s, ids, w) = makeList()
        defer { list.detach(); w.close() }
        // Give the nested layer, clipped layer and group styles too so every indent/prefix case is checked.
        var style = LayerStyle()
        style.colorOverlay = ColorOverlayEffect()
        s.perform("Style variants") { d in
            d.updateLayer(ids[4]) { $0.style = style }  // nested inside group (depth 1)
            d.updateLayer(ids[2]) { $0.style = style; $0.isClippingMask = true }  // clipped layer
            d.updateLayer(ids[3]) { $0.style = style }  // expanded group
        }
        list.view?.layoutSubtreeIfNeeded()

        for (id, kind) in [(ids[1], LayerEffectKind.dropShadow), (ids[4], .colorOverlay), (ids[2], .colorOverlay), (ids[3], .colorOverlay)] {
            let parent = try #require(cell(list, id))
            let effects = try #require(effectCell(list, .effects(id)))
            let child = try #require(effectCell(list, .effect(id, kind)))
            parent.layoutSubtreeIfNeeded()
            effects.layoutSubtreeIfNeeded()
            child.layoutSubtreeIfNeeded()
            #expect(abs(effects.eyeSymbolMinX - parent.thumbnailVisualMinX) <= 0.5)
            #expect(abs(child.eyeSymbolMinX - parent.thumbnailVisualMinX) <= 0.5)
            #expect(effects.eyeFrame.minX > LayerRowMetrics.pad, "inset past the parent layer's visibility toggle")
            #expect(child.titleFrame.minX > effects.titleFrame.minX, "child effect name stays indented under Effects")
            #expect(effects.hitButton(at: CGPoint(x: 16, y: effects.bounds.midY)) == nil)
            #expect(effects.hitButton(at: CGPoint(x: effects.eyeFrame.midX, y: effects.eyeFrame.midY)) != nil)
        }

        // Portrait canvas: fitted preview thumbnail is horizontally inset inside its 32 pt slot.
        var portrait = Document(size: IntSize(width: 256, height: 512), background: .white)
        let bgID = try #require(portrait.layers.first?.id)
        portrait.updateLayer(bgID) { $0.style = style }
        let ps = EditorSession(document: portrait, name: "Portrait", app: AppModel())
        let plist = LayersListController(session: ps)
        let pview = plist.makeView()
        let pw = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 300), styleMask: [.titled],
                          backing: .buffered, defer: false)
        pw.isReleasedWhenClosed = false
        pw.contentView = pview
        defer { plist.detach(); pw.close() }
        pview.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        pview.layoutSubtreeIfNeeded()
        let pParent = try #require(cell(plist, bgID))
        let pEffects = try #require(effectCell(plist, .effects(bgID)))
        let pChild = try #require(effectCell(plist, .effect(bgID, .colorOverlay)))
        pParent.layoutSubtreeIfNeeded()
        pEffects.layoutSubtreeIfNeeded()
        pChild.layoutSubtreeIfNeeded()
        #expect(pParent.thumbnailVisualMinX > LayerRowMetrics.thumbnailSlotX(for: try #require(ps.layerRows.row(bgID)?.state)))
        #expect(abs(pEffects.eyeSymbolMinX - pParent.thumbnailVisualMinX) <= 0.5)
        #expect(abs(pChild.eyeSymbolMinX - pParent.thumbnailVisualMinX) <= 0.5)
    }

    @Test func selectionRetintsOnlyTheTwoRowsInPlace() {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        let before = (0..<list.items.count).map { list.view?.table.view(atColumn: 0, row: $0, makeIfNecessary: false) }
        #expect(cell(list, ids[0])?.fillKind == .active)
        s.selectLayer(ids[2])
        #expect(cell(list, ids[0])?.fillKind == LayerListRowBase.Fill.none)
        #expect(cell(list, ids[2])?.fillKind == .active)
        let after = (0..<list.items.count).map { list.view?.table.view(atColumn: 0, row: $0, makeIfNecessary: false) }
        #expect(zip(before, after).allSatisfy { $0 === $1 }, "no row was rebuilt")
    }

    @Test func clicksSelectExtendAndToggle() {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        list.select(ids[2], modifiers: [])
        #expect(s.document.activeLayerID == ids[2])
        list.select(ids[0], modifiers: .shift)   // Paint 2 … Paint 0 (Paint 1 between them)
        #expect(s.document.selectedLayerIDs == [ids[0], ids[1], ids[2]])
        #expect(cell(list, ids[1])?.fillKind == .selected)
        list.select(ids[1], modifiers: .command)
        #expect(!s.document.selectedLayerIDs.contains(ids[1]))
    }

    @Test func keyboardMovesSelectsAndEdits() {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        #expect(list.keyDown(key(NSUpArrowFunctionKey, code: 126)))
        #expect(s.document.activeLayerID == ids[1])
        #expect(list.keyDown(key(NSDownArrowFunctionKey, code: 125, .shift)))
        #expect(s.document.selectedLayerIDs == [ids[0], ids[1]])
        s.selectLayer(ids[0])
        #expect(list.keyDown(key(NSUpArrowFunctionKey, code: 126, .command)))
        #expect(s.document.layers.firstIndex { $0.id == ids[0] } == 2, "⌘↑ moves the layer up one")
        #expect(list.keyDown(key(0x20, code: 49)))
        #expect(s.document.layer(ids[0])?.isVisible == false, "Space hides")
        s.selectLayer(ids[3])
        #expect(list.keyDown(key(NSLeftArrowFunctionKey, code: 123)))
        #expect(!list.items.contains(.layer(ids[4])), "← collapses the group")
        #expect(list.keyDown(key(NSRightArrowFunctionKey, code: 124)))
        #expect(list.items.contains(.layer(ids[4])))
        #expect(list.keyDown(key(0x0D, code: 36)))
        #expect(list.renaming == ids[3], "Return renames the active layer")
        #expect(!list.keyDown(key(0x61, code: 0)), "other keys pass through")
    }

    @Test func renameCommitsOnceAndEscapeCancels() {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        let steps = s.history.entries.count
        list.beginRename(ids[2])
        #expect(list.renaming == ids[2])
        list.finishRename(ids[2], "Sky")
        #expect(list.renaming == nil)
        #expect(s.document.layer(ids[2])?.name == "Sky")
        #expect(s.history.entries.count == steps + 1)
        list.beginRename(ids[2])
        list.finishRename(ids[2], nil)
        #expect(s.document.layer(ids[2])?.name == "Sky")
        #expect(s.history.entries.count == steps + 1)
    }

    @Test func dropZonesMoveLayersLikeBefore() throws {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        let rows = s.layerRows
        // Paint 0 above Paint 2: top of the root stack below the group.
        var (p, i) = LayersListController.destination(of: ids[0], zone: .above, row: try #require(rows.row(ids[2])), in: s.document)
        s.moveLayer(ids[0], toParent: p, index: i)
        #expect(s.document.layers.map(\.id).suffix(3) == [ids[2], ids[0], ids[3]])
        // Paint 1 into the group: on top of its children.
        (p, i) = LayersListController.destination(of: ids[1], zone: .into, row: try #require(rows.row(ids[3])), in: s.document)
        s.moveLayer(ids[1], toParent: p, index: i)
        #expect(s.document.layer(ids[3])?.children?.map(\.id) == [ids[4], ids[5], ids[1]])
        // Below an expanded group's row: the group's top.
        (p, i) = LayersListController.destination(of: ids[2], zone: .below, row: try #require(rows.row(ids[3])), in: s.document)
        #expect(p == ids[3] && i == 3)
        #expect(list.items.contains(.layer(ids[1])))
    }

    @Test func addingALayerInsertsOneRow() {
        let (list, s, _, w) = makeList()
        defer { w.close() }
        let n = list.view?.table.numberOfRows ?? 0
        s.newLayer()
        #expect(list.view?.table.numberOfRows == n + 1)
        #expect(list.items.first == .layer(s.document.activeLayerID!) || list.items.contains(.layer(s.document.activeLayerID!)))
        s.undo()
        #expect(list.view?.table.numberOfRows == n)
    }

    @Test func emptyDocumentShowsTheNote() {
        let (list, s, _, w) = makeList()
        defer { w.close() }
        #expect(list.view?.showsEmptyNote == false)
        s.perform("Clear") { d in d.layers = []; d.activeLayerID = nil; d.selectedLayerIDs = [] }
        #expect(list.items.isEmpty)
        #expect(list.view?.showsEmptyNote == true)
    }

    @Test func accessibilityNamesRowsAndActions() throws {
        let (list, _, ids, w) = makeList()
        defer { w.close() }
        #expect(list.accessibilityLabel(for: .layer(ids[0])) == "Paint 0, pixel layer")
        let names = try #require(list.accessibilityActions(for: .layer(ids[3]))).map(\.name)
        #expect(names == ["Select", "Rename", "Blending Options", "Move up", "Move down", "Hide", "Collapse"])
        #expect(list.accessibilityLabel(for: .effect(ids[1], .dropShadow)) == "Drop Shadow")
        #expect(effectCell(list, .effect(ids[1], .dropShadow))?.accessibilityLabel() == "Drop Shadow", "the table reads its cells")
        #expect(cell(list, ids[3])?.accessibilityCustomActions()?.map(\.name) == names)
        #expect(list.accessibilityActions(for: .effects(ids[1]))?.map(\.name) == ["Edit", "Hide"])
    }

    /// The rows draw their own selection, and the table has to know it for assistive apps.
    @Test func theTableSaysWhichLayersAreSelected() throws {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        let table = try #require(list.view?.table)
        func expect(_ names: [String], _ comment: Comment) {
            let read = TableAccessibility(table)
            #expect(read.selected == names && read.selectedCount == names.count, comment)
        }
        expect(["Paint 0, pixel layer, painting here"], "as the list opens")
        s.selectLayer(ids[1], extend: true)
        s.selectLayer(ids[2], extend: true)
        expect(["Paint 2, pixel layer, painting here", "Paint 1, pixel layer", "Paint 0, pixel layer"], "three layers")
        list.toggleEffects(ids[1])
        expect(["Paint 2, pixel layer, painting here", "Paint 1, pixel layer", "Paint 0, pixel layer"], "the rows below moved up")
        s.selectLayer(ids[0])
        for step in [1, 1, -1, -1] {
            s.moveLayer(ids[0], by: step)
            expect(["Paint 0, pixel layer, painting here"], "a moved layer")
        }
        s.newLayer()
        expect(["\(s.document.activeLayer?.name ?? ""), pixel layer, painting here"], "a new layer")
        s.undo()
        expect(["Paint 0, pixel layer, painting here"], "after Undo")
        table.selectAll(nil)
        table.deselectAll(nil)
        expect(["Paint 0, pixel layer, painting here"], "only the document changes it")
    }

    // MARK: Events through the real table (hit-testing the row parts)

    /// A point in window coordinates inside `id`'s row, `x` points from the row's left edge.
    private func point(_ list: LayersListController, _ id: LayerID, x: CGFloat) -> NSPoint {
        let table = list.view!.table
        let row = list.items.firstIndex(of: .layer(id))!
        let r = table.rect(ofRow: row)
        return table.convert(NSPoint(x: r.minX + x, y: r.midY), to: nil)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint, _ w: NSWindow, clicks: Int = 1, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// A click on a row: buttons get their action (as their own mouse tracking would send it); anything else
    /// goes through the list's mouse-down / mouse-up handling, which hit-tests the row's parts.
    private func click(_ list: LayersListController, _ id: LayerID, x: CGFloat, _ w: NSWindow, clicks: Int = 1, mods: NSEvent.ModifierFlags = []) {
        let p = point(list, id, x: x)
        let table = list.view!.table
        let row = list.items.firstIndex(of: .layer(id))!
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? LayerRowCell,
           let button = cell.hitButton(at: cell.convert(p, from: nil)) {
            button.action?()
            return
        }
        for c in 1...clicks {
            list.mouseDown(mouse(.leftMouseDown, p, w, clicks: c, mods))
            list.mouseUp(mouse(.leftMouseUp, p, w, clicks: c, mods))
        }
    }

    @Test func clicksOnRowPartsDoWhatTheyDidBefore() throws {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        // Row layout: 4 pad, 24 eye, 4, indent, 4, 32 thumbnail, 4, name.
        let nameX: CGFloat = 4 + 24 + 4 + 4 + 32 + 4 + 10
        click(list, ids[2], x: nameX, w)
        #expect(s.document.activeLayerID == ids[2], "a click on the name selects")
        click(list, ids[0], x: nameX, w, mods: .shift)
        #expect(s.document.selectedLayerIDs == [ids[0], ids[1], ids[2]], "⇧-click selects the range")
        click(list, ids[0], x: 16, w)
        #expect(s.document.layer(ids[0])?.isVisible == false, "the eye hides")
        click(list, ids[0], x: 16, w)
        #expect(s.document.layer(ids[0])?.isVisible == true)
        click(list, ids[1], x: 4 + 24 + 4 + 4 + 16, w, mods: .command)
        #expect(s.document.selection != nil, "⌘-click on the thumbnail selects the layer's pixels")
        click(list, ids[1], x: nameX, w, clicks: 2)
        #expect(list.renaming == ids[1], "double-click on the name renames")
        list.finishRename(ids[1], nil)
        let groupRow = try #require(s.layerRows.row(ids[3]))
        #expect(groupRow.state.groupExpanded == true)
        click(list, ids[3], x: 4 + 24 + 4 + 4 + 10, w)   // disclosure
        #expect(s.layerRows.row(ids[3])?.state.groupExpanded == false, "the disclosure collapses the group")
    }

    @Test func optionClickOnBoundaryTogglesTheUpperSibling() throws {
        let (list, session, ids, window) = makeList()
        defer { list.detach(); window.close() }
        session.selectLayer(ids[0])
        session.addAdjustmentLayer(.invert)
        let adjustment = try #require(session.document.activeLayerID)
        // Keep the base active. The action targets the row at the boundary.
        session.selectLayer(ids[0])
        let table = try #require(list.view?.table)
        let upper = table.rect(ofRow: try #require(list.items.firstIndex(of: .layer(adjustment))))
        let nearBoundary = NSPoint(x: upper.midX, y: upper.maxY - 1)
        #expect(list.clippingLayer(at: nearBoundary, modifiers: []) == nil)
        #expect(list.clippingLayer(at: nearBoundary, modifiers: .option) == adjustment)
        #expect(list.clippingLayer(at: NSPoint(x: upper.midX, y: upper.maxY + 1), modifiers: .option) == adjustment)
        let group = table.rect(ofRow: try #require(list.items.firstIndex(of: .layer(ids[3]))))
        #expect(list.clippingLayer(at: NSPoint(x: group.midX, y: group.maxY - 1), modifiers: .option) == nil)
        let location = table.convert(nearBoundary, to: nil)
        let historyIndex = session.history.currentIndex
        table.mouseDown(with: mouse(.leftMouseDown, location, window, .option))
        table.mouseUp(with: mouse(.leftMouseUp, location, window, .option))
        #expect(session.document.layer(adjustment)?.isClippingMask == true)
        #expect(session.document.activeLayerID == ids[0])
        #expect(session.history.currentIndex == historyIndex + 1)
        table.mouseDown(with: mouse(.leftMouseDown, location, window, .option))
        table.mouseUp(with: mouse(.leftMouseUp, location, window, .option))
        #expect(session.document.layer(adjustment)?.isClippingMask == false)
        #expect(session.history.currentIndex == historyIndex + 2)
    }

    @Test func contextMenusListTheSameItems() throws {
        let (list, s, ids, w) = makeList()
        defer { w.close() }
        let row1 = try #require(s.layerRows.row(ids[1]))
        let row4 = try #require(s.layerRows.row(ids[4]))
        let menu = LayerMenus.layer(row1, session: s, rename: {})
        let titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(titles == ["Rename…", "Duplicate Layer", "Delete Layer", "-", "Select Pixels", "Lock Layer", "Blending Options…",
                           "Copy Layer Style", "Paste Layer Style", "Clear Layer Style", "-", "Add Layer Mask",
                           "Add Vector Mask", "Add Vector Mask from Current Path", "Create Clipping Mask", "-", "Bring Forward", "Send Backward", "-", "Merge Down", "Group Layers"])
        #expect(menu.items.first { $0.title == "Paste Layer Style" }?.isEnabled == false, "nothing copied yet")
        let inGroup = LayerMenus.layer(row4, session: s, rename: {})
        #expect(inGroup.items.contains { $0.title == "Move Out of Group" })
        let effect = try #require(LayerMenus.effect(.dropShadow, row1, session: s))
        #expect(effect.items.map(\.title) == ["Edit Drop Shadow…", "Hide Drop Shadow", "", "Delete Drop Shadow"])
        effect.items.last.map { item in _ = (item.target as? NSObject)?.perform(item.action, with: item) }
        #expect(s.document.layer(ids[1])?.style?.dropShadow == nil, "the menu item acts")
        _ = list
    }
}
