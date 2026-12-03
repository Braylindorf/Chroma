import AppKit
import ChromaCore
@testable import ChromaUI
import Foundation
import Testing

/// Drag and drop and hover through the real `NSTableView`: the drag source builds its item, the table's drop
/// delegate is called with a dragging location at real row coordinates (zones, drop feedback on the row, accept),
/// and hover goes through the table's own mouse-moved handling. The AppKit dragging session itself (driven by
/// the window server from the real pointer) is not started here.
@MainActor
@Suite(.serialized) struct LayersDragHoverTests {
    /// Panel order (top first): Group, Inside B, Inside A, Paint 2, Paint 1 (+ Effects, Drop Shadow), Paint 0, Background.
    private func make() -> (LayersListController, EditorSession, [LayerID], NSWindow) {
        var d = Document(size: IntSize(width: 256, height: 256), background: .white)
        var ids: [LayerID] = []
        for i in 0..<3 {
            var l = Layer.pixels("Paint \(i)")
            if i == 1 { var st = LayerStyle(); st.dropShadow = DropShadowEffect(); l.style = st }
            ids.append(l.id)
            d.layers.append(l)
        }
        let kids = [Layer.pixels("Inside A"), Layer.pixels("Inside B")]
        let g = Layer.group("Group", children: kids)
        d.layers.append(g)
        ids.append(g.id)
        ids.append(contentsOf: kids.map(\.id))
        d.setActiveLayer(ids[0])
        let s = EditorSession(document: d, name: "Drag", app: AppModel())
        let list = LayersListController(session: s)
        let view = list.makeView()
        let w = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        view.layoutSubtreeIfNeeded()
        return (list, s, ids, w)
    }

    /// A window point in `item`'s row at `fraction` of its height from the top.
    private func point(_ list: LayersListController, _ item: LayerListItem, _ fraction: CGFloat) -> NSPoint {
        let t = list.view!.table
        let r = t.rect(ofRow: list.items.firstIndex(of: item)!)
        return t.convert(NSPoint(x: r.midX, y: r.minY + r.height * fraction), to: nil)
    }

    private func cell(_ list: LayersListController, _ id: LayerID) -> LayerRowCell? {
        list.view?.table.view(atColumn: 0, row: list.items.firstIndex(of: .layer(id))!, makeIfNecessary: false) as? LayerRowCell
    }

    private func validate(_ list: LayersListController, at p: NSPoint) -> NSDragOperation {
        let t = list.view!.table
        return list.tableView(t, validateDrop: FakeDrag(p, t.window), proposedRow: 0, proposedDropOperation: .on)
    }

    private func drop(_ list: LayersListController, at p: NSPoint) -> Bool {
        let t = list.view!.table
        return list.tableView(t, acceptDrop: FakeDrag(p, t.window), row: 0, dropOperation: .on)
    }

    @Test func dragSourceBuildsAnItemWithTheLayerAndARowImage() throws {
        let (list, _, ids, w) = make()
        defer { w.close() }
        let item = try #require(list.prepareDrag(.layer(ids[2]), part: .name))
        #expect(item.draggingFrame.height == LayerRowMetrics.height)
        #expect(item.imageComponents?.isEmpty == false, "a snapshot of the row follows the pointer")
        let pb = try #require(item.item as? NSPasteboardItem)
        #expect(pb.string(forType: .chromaLayer) == ids[2].raw.uuidString)
        list.endDrag()
    }

    @Test func dropZonesShowFeedbackAndMoveTheLayer() {
        let (list, s, ids, w) = make()
        defer { w.close() }
        _ = list.prepareDrag(.layer(ids[0]), part: .blank)
        // Upper half of Paint 2: above it, with the drop line on that row.
        #expect(validate(list, at: point(list, .layer(ids[2]), 0.25)) == .move)
        #expect(list.drop == LayerDropTarget(row: ids[2], zone: .above))
        #expect(cell(list, ids[2])?.dropZone == .above)
        // Middle of the group row: into it (the row shows the into border).
        #expect(validate(list, at: point(list, .layer(ids[3]), 0.5)) == .move)
        #expect(list.drop == LayerDropTarget(row: ids[3], zone: .into))
        #expect(cell(list, ids[2])?.dropZone == nil, "the previous row's feedback is cleared")
        #expect(cell(list, ids[3])?.dropZone == .into)
        // Onto itself: refused.
        #expect(validate(list, at: point(list, .layer(ids[0]), 0.5)) == [])
        #expect(list.drop == nil)
        // Lower half of Paint 2: below it. Drop.
        #expect(validate(list, at: point(list, .layer(ids[2]), 0.75)) == .move)
        #expect(drop(list, at: point(list, .layer(ids[2]), 0.75)))
        #expect(s.document.layers.map(\.id)[1...3] == [ids[1], ids[0], ids[2]], "Paint 0 now sits right under Paint 2")
        #expect(list.drop == nil)
    }

    @Test func belowTheLastRowIsTheBottomOfTheStack() {
        let (list, s, ids, w) = make()
        defer { w.close() }
        _ = list.prepareDrag(.layer(ids[2]), part: .blank)
        let t = list.view!.table
        let last = t.rect(ofRow: list.items.count - 1)
        let below = t.convert(NSPoint(x: last.midX, y: last.maxY + 30), to: nil)
        #expect(validate(list, at: below) == .move)
        #expect(drop(list, at: below))
        #expect(s.document.layers.first?.id == ids[2])
    }

    @Test func stylesDropOntoWholeLayers() {
        let (list, s, ids, w) = make()
        defer { w.close() }
        _ = list.prepareDrag(.effect(ids[1], .dropShadow), part: .blank)
        #expect(validate(list, at: point(list, .layer(ids[2]), 0.2)) == .move)
        #expect(list.drop == LayerDropTarget(row: ids[2], zone: .into), "effects land on the whole layer")
        #expect(drop(list, at: point(list, .layer(ids[2]), 0.2)))
        #expect(s.document.layer(ids[2])?.style?.dropShadow != nil)
        #expect(s.document.layer(ids[1])?.style?.dropShadow == nil, "without ⌥ the effect moves")
    }

    @Test func hoverTintsTheRowAndTheButtonUnderThePointer() throws {
        let (list, _, ids, w) = make()
        defer { w.close() }
        let t = list.view!.table
        let p = point(list, .layer(ids[2]), 0.5)
        t.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: 0,
                                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        #expect(cell(list, ids[2])?.fillKind == .hover)
        // Over Paint 2's eye (4 pt in, 24 pt wide).
        let r = t.rect(ofRow: list.items.firstIndex(of: .layer(ids[2]))!)
        let eye = t.convert(NSPoint(x: r.minX + 16, y: r.midY), to: nil)
        t.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: eye, modifierFlags: [], timestamp: 0,
                                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        let c = try #require(cell(list, ids[2]))
        #expect(c.hitButton(at: c.convert(eye, from: nil))?.isHovered == true)
        t.mouseExited(with: try #require(NSEvent.enterExitEvent(with: .mouseExited, location: eye, modifierFlags: [], timestamp: 0,
                                                                windowNumber: w.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        #expect(cell(list, ids[2])?.fillKind == LayerListRowBase.Fill.none)
        #expect(c.hitButton(at: c.convert(eye, from: nil))?.isHovered == false)
        // The active row keeps its selection tint under the pointer.
        t.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point(list, .layer(ids[0]), 0.5), modifierFlags: [],
                                                           timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        #expect(cell(list, ids[0])?.fillKind == .active)
    }
}

/// The parts of `NSDraggingInfo` the list reads (location) plus inert answers for the rest.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let location: NSPoint
    weak var win: NSWindow?
    init(_ p: NSPoint, _ w: NSWindow?) { location = p; win = w }
    var draggingDestinationWindow: NSWindow? { win }
    var draggingSourceOperationMask: NSDragOperation { [.move, .copy] }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: .drag) }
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
