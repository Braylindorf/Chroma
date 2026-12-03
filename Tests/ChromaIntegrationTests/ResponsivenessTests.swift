import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Observation granularity, throttling and cancellation behind the UI responsiveness work. These test the
/// models SwiftUI observes, not SwiftUI itself: a row model whose `state` isn't written can't re-render.
@MainActor
@Suite struct ResponsivenessTests {
    /// Background, three painted layers and a group of two.
    private func makeSession() -> (EditorSession, [LayerID]) {
        let size = IntSize(width: 512, height: 512)
        var d = Document(size: size, background: .white)
        var ids: [LayerID] = []
        for i in 0..<3 {
            var buf = PixelBuffer(width: 64, height: 64)
            buf.fill(RGBA(r: 1, g: 0, b: 0))
            let l = Layer.pixels("Paint \(i)", buffer: buf, at: IntPoint(x: i * 100, y: 40))
            ids.append(l.id)
            d.layers.append(l)
        }
        let kids = [Layer.pixels("Inside A"), Layer.pixels("Inside B")]
        let group = Layer.group("Group", children: kids)
        d.layers.append(group)
        ids.append(group.id)
        ids.append(contentsOf: kids.map(\.id))
        d.setActiveLayer(ids[0])
        return (EditorSession(document: d, name: "Test", app: AppModel()), ids)
    }

    private func identities(_ s: EditorSession) -> [ObjectIdentifier] { s.layerRows.rows.map { ObjectIdentifier($0) } }

    @Test func visibilityChangeTouchesOneRow() {
        let (s, ids) = makeSession()
        let before = identities(s)
        s.setVisibility(ids[1], false)
        #expect(s.layerRows.lastChanged == [ids[1]])
        #expect(identities(s) == before, "the row list (and so the panel body) isn't invalidated")
        #expect(s.layerRows.row(ids[1])?.state.isVisible == false)
    }

    @Test func paintingOneLayerTouchesOnlyItsRow() {
        let (s, ids) = makeSession()
        let key = s.layerRows.row(ids[2])?.thumbnails.layer
        let state = s.layerRows.row(ids[2])?.state
        s.document.updateLayer(ids[2]) { l in
            l.withPixels { r in
                var px = PixelBuffer(width: 8, height: 8)
                px.fill(RGBA(r: 0, g: 0, b: 1))
                r.write(px, atDocument: IntPoint(x: 200, y: 40))
            }
        }
        s.commit("Brush")
        #expect(s.layerRows.lastChanged == [ids[2]])
        #expect(s.layerRows.row(ids[2])?.thumbnails.layer != key, "the thumbnail key follows the tile versions")
        #expect(s.layerRows.row(ids[2])?.state == state, "the row itself (buttons, menus, gestures) doesn't re-render")
    }

    @Test func selectingTouchesOldAndNewActiveRows() {
        let (s, ids) = makeSession()
        s.selectLayer(ids[2])
        #expect(s.layerRows.lastChanged == [ids[0], ids[2]])
        #expect(s.layerRows.active?.id == ids[2])
    }

    @Test func hidingAGroupDimsItsChildren() {
        let (s, ids) = makeSession()
        s.setVisibility(ids[3], false)
        #expect(s.layerRows.lastChanged == [ids[3], ids[4], ids[5]])
        #expect(s.layerRows.row(ids[4])?.state.isEffectivelyVisible == false)
        #expect(s.layerRows.row(ids[4])?.state.isVisible == true)
    }

    @Test func reorderingReplacesTheRowList() {
        let (s, ids) = makeSession()
        let before = identities(s)
        s.moveLayer(ids[0], by: 1)
        #expect(identities(s) != before)
        #expect(Set(identities(s)) == Set(before), "rows keep their models; only the order changes")
    }

    @Test func collapsingAGroupDropsItsRows() {
        let (s, ids) = makeSession()
        #expect(s.layerRows.rows.count == 7)
        s.setGroupExpanded(ids[3], false)
        #expect(s.layerRows.rows.count == 5)
        #expect(s.layerRows.row(ids[4]) == nil)
    }

    @Test func noOpCommitChangesNothing() {
        let (s, _) = makeSession()
        let facts = s.menuFacts
        s.perform("Nothing") { _ in }
        #expect(s.layerRows.lastChanged.isEmpty)
        #expect(s.menuFacts == facts)
    }

    // MARK: View summary and menu facts

    @Test func panningLeavesTheViewSummaryAlone() {
        let (s, _) = makeSession()
        var v = s.viewport
        v.zoom = 0.5
        s.viewport = v
        let summary = s.viewSummary
        for i in 0..<20 { v.center.x += Double(i); s.viewport = v }
        #expect(s.viewSummary == summary)
        v.zoom = 2
        s.viewport = v
        #expect(s.viewSummary.zoom == 2)
    }

    @Test func menuFactsFollowAvailability() {
        let (s, ids) = makeSession()
        #expect(s.menuFacts.isClippingMask == false)
        s.selectLayer(ids[1])
        let facts = s.menuFacts
        s.selectLayer(ids[2])
        #expect(s.menuFacts == facts, "two plain pixel layers answer every menu question the same way")
        s.toggleClippingMask(ids[2])
        #expect(s.menuFacts.isClippingMask == true)
        #expect(s.availability.mergeDown == nil)
    }

    // MARK: Pointer throttling

    @Test func pointerPublisherThrottlesAndLandsTheLastPosition() {
        var now = 0.0
        var pending: [(Double, () -> Void)] = []
        var published: [CGPoint?] = []
        let p = PointerPublisher(interval: 1.0 / 30, clock: { now }, schedule: { delay, work in pending.append((now + delay, work)) }) {
            published.append($0)
        }
        // 120 Hz for half a second.
        for i in 0..<60 {
            now = Double(i) / 120
            p.submit(CGPoint(x: Double(i) * 3, y: 10))
            while let first = pending.first, first.0 <= now { pending.removeFirst(); first.1() }
        }
        now += 1
        for (_, work) in pending { work() }
        #expect(published.count <= 17, "≈30 Hz, not 120 Hz (\(published.count) writes)")
        #expect(published.last == CGPoint(x: 177, y: 10), "the final position always lands")
    }

    @Test func pointerPublisherSkipsSubPixelMovesAndWritesNilAtOnce() {
        var now = 0.0
        var published: [CGPoint?] = []
        let p = PointerPublisher(interval: 0, clock: { now }, schedule: { _, work in work() }) { published.append($0) }
        p.submit(CGPoint(x: 10.1, y: 5.2))
        now = 1; p.submit(CGPoint(x: 10.7, y: 5.9))
        #expect(published.count == 1, "same pixel")
        now = 2; p.submit(nil)
        #expect(published.count == 2 && published.last == .some(nil))
    }

    // MARK: Thumbnails

    @Test func thumbnailWorkStopsWhenCancelled() async {
        var buf = PixelBuffer(width: 2048, height: 2048)
        buf.fill(RGBA(r: 0, g: 1, b: 0))
        let layer = Layer.pixels("Big", buffer: buf)
        let raster = layer.raster!
        let task = Task.detached { () -> CGImage? in
            while !Task.isCancelled { await Task.yield() }
            return ImageSampling.thumbnail(of: raster, canvas: IntSize(width: 2048, height: 2048), maxSide: 64,
                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        task.cancel()
        #expect(await task.value == nil)
        // Uncancelled, the same call produces an image.
        let image = ImageSampling.thumbnail(of: raster, canvas: IntSize(width: 2048, height: 2048), maxSide: 64,
                                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        #expect(image?.width == 64)
    }

    @Test func layerBoundsAreMeasuredOffTheMainThreadAndCached() async {
        let (s, ids) = makeSession()
        guard let r = s.document.layer(ids[1])?.raster else { Issue.record("no raster"); return }
        let key = LayerBounds.Key(ids[1], r)
        let result = await LayerBounds.measure(r, key: key)
        #expect(result?.bounds == IntRect(x: 100, y: 40, width: 64, height: 64))
        #expect(LayerBounds.cached(key) == .some(IntRect(x: 100, y: 40, width: 64, height: 64)))
    }

    // MARK: Main-thread monitor

    @Test func busyIntervalsSumInsideAWindow() {
        let busy = [MainThreadMonitor.Busy(start: 0, end: 1), MainThreadMonitor.Busy(start: 2, end: 4)]
        #expect(busy.busy(from: 0.5, to: 3) == 1.5)
        #expect(busy.busy(from: 5, to: 6) == 0)
    }
}
