import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct MaskAdjustmentsWorkflowTests {
    private typealias F = VectorMaskFixture

    @Test(arguments: F.Mode.all)
    private func liveAdjustmentSelectionAndApply(mode: F.Mode) throws {
        var layer = F.pixels("Subject", mode)
        let point = IntPoint(x: 15, y: 10)
        var mask = LayerMask(size: IntSize(width: 8, height: 12), fill: 255, origin: IntPoint(x: 8, y: 5))
        mask.buffer.data = [UInt8](repeating: 0, count: mask.size.area)
        layer.mask = mask
        let session = F.session(try F.document(mode, [layer]))
        let id = layer.id
        let before = session.history.current.id
        let stored = try #require(session.document.layer(id)?.mask)

        session.setMaskAdjustment(.density, value: 72, for: id, vector: false, commit: false)
        session.setMaskAdjustment(.density, value: 50, for: id, vector: false, commit: false)
        #expect(session.history.current.id == before)
        #expect(abs(try F.alpha(session, point) - 0.5) < 0.006)
        session.setMaskAdjustment(.density, value: 50, for: id, vector: false, commit: true)
        let changed = session.history.current.id
        #expect(changed != before)
        session.setMaskAdjustment(.density, value: 50, for: id, vector: false, commit: true)
        #expect(session.history.current.id == changed)
        session.undo()
        #expect(try F.alpha(session, point) == 0)
        session.redo()
        #expect(abs(try F.alpha(session, point) - 0.5) < 0.006)

        session.setMaskAdjustment(.feather, value: 3, for: id, vector: false, commit: true)
        let expected = try F.alpha(session, point)
        #expect(expected > 0.5 && expected < 1)
        #expect(session.document.layer(id)?.mask?.wordBuffer == stored.wordBuffer)
        #expect(session.document.layer(id)?.mask?.buffer == stored.buffer)
        if mode.ink != nil {
            #expect(abs(session.document.mergedInks(at: point).alpha - expected) < 0.006)
        }

        session.selectMaskPixels(id)
        #expect(abs((session.document.selection?.coverage(point.x, point.y) ?? 0) - expected) < 0.006)
        session.applyMask(id)
        #expect(session.document.layer(id)?.mask == nil)
        #expect(abs(try F.alpha(session, point) - expected) < 0.006)
        session.undo()
        #expect(session.document.layer(id)?.mask?.adjustments.feather == 3)

        session.setMaskAdjustment(.density, value: 100, for: id, vector: false, commit: true)
        session.setMaskAdjustment(.feather, value: 0, for: id, vector: false, commit: true)
        #expect(try F.alpha(session, point) == 0)
    }

    @Test(arguments: F.Mode.all)
    private func mergeBakesCombinedMasks(mode: F.Mode) throws {
        var layer = F.pixels("Subject", mode)
        layer.mask = LayerMask(size: F.size, fill: 64)
        layer.mask?.adjustments = MaskAdjustments(density: 0.5)
        layer.vectorMask = try F.vectorMask()
        layer.vectorMask?.adjustments = MaskAdjustments(density: 0.5, feather: 3)
        var behind = F.pixels("Transparent backdrop", mode)
        behind.opacity = 0
        let session = F.session(try F.document(mode, [behind, layer]))
        let points = [F.inside, F.hole, F.outside, IntPoint(x: 7, y: 15)]
        let before = try points.map { try F.alpha(session, $0) }
        #expect(before[0] > before[3] && before[3] > before[2])
        session.mergeVisible()
        #expect(session.document.layers.count == 1)
        #expect(session.document.layers.first?.mask == nil && session.document.layers.first?.vectorMask == nil)
        for (point, expected) in zip(points, before) {
            #expect(abs(try F.alpha(session, point) - expected) < 0.008)
        }
    }

    @Test func resizeScalesBothRadiiAndCanvasResizeRetainsThem() throws {
        var layer = F.pixels("Subject")
        layer.mask = LayerMask(size: F.size)
        layer.mask?.adjustments = MaskAdjustments(density: 0.75, feather: 4)
        layer.vectorMask = try F.vectorMask()
        layer.vectorMask?.adjustments = MaskAdjustments(density: 0.25, feather: 6)
        let session = try F.session([layer])
        let size = IntSize(width: F.size.width * 2, height: F.size.height * 2)
        session.resizeImage(to: size, interpolation: .nearestNeighbor, resolution: 72)
        #expect(session.document.activeLayer?.mask?.adjustments == MaskAdjustments(density: 0.75, feather: 8))
        #expect(session.document.activeLayer?.vectorMask?.adjustments == MaskAdjustments(density: 0.25, feather: 12))
        session.resizeCanvasCentered(to: F.size)
        #expect(session.document.activeLayer?.mask?.adjustments.feather == 8)
        #expect(session.document.activeLayer?.vectorMask?.adjustments.feather == 12)
    }

    @Test func brushCanPaintPastTheStoredMaskAndUndo() throws {
        var layer = F.pixels("Subject")
        layer.mask = LayerMask(size: IntSize(width: 6, height: 6), origin: IntPoint(x: 8, y: 8))
        layer.mask?.adjustments = MaskAdjustments(density: 0.5, feather: 6)
        let session = try F.session([layer])
        let point = IntPoint(x: 33, y: 25)
        let start = ToolEvent(location: CGPoint(x: 33, y: 25))
        let end = ToolEvent(location: CGPoint(x: 39, y: 25))
        session.paintTarget = .mask
        session.setActiveTool(.brush)
        session.activeTool.mouseDown(start, session)
        session.activeTool.mouseDragged(end, session)
        session.activeTool.mouseUp(end, session)
        session.endPendingToolEdits()
        let stored = try #require(session.document.activeLayer?.mask)
        #expect(stored.value(atDocument: point) < 255)
        #expect(stored.adjustments == MaskAdjustments(density: 0.5, feather: 6))
        let alpha = try F.alpha(session, point)
        let cpu = CPUComposite(session.document).pixel(at: point).w
        #expect(abs(alpha - cpu) < 0.005)
        #expect(alpha >= 0.5 - 1.0 / 255 && alpha < 1, "effective alpha: \(alpha)")
        session.undo()
        #expect(session.document.activeLayer?.mask?.size == IntSize(width: 6, height: 6))
        #expect(try F.alpha(session, point) == 1)
        session.redo()
        #expect(try F.alpha(session, point) == alpha)
    }

    private struct Properties: NSViewRepresentable {
        let controller: PropertiesController
        func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
        func updateNSView(_ view: PropertiesPanelView, context: Context) {}
    }

    @Test(arguments: [false, true])
    func hostedControls(dark: Bool) async throws {
        _ = NSApplication.shared
        var layer = F.pixels("Subject")
        layer.mask = LayerMask(size: F.size, fill: 128)
        layer.vectorMask = try F.vectorMask()
        let session = try F.session([layer])
        let prefs = CanvasPreferences(defaults: TestDefaults.make("mask-settings"))
        let controller = PropertiesController(session: session, app: session.app, prefs: prefs)
        let panel = HostedPanel(Properties(controller: controller), size: CGSize(width: 300, height: 1000))
        panel.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { controller.detach(); panel.close() }

        let labels = ["Layer mask density", "Layer mask feather", "Vector mask density", "Vector mask feather"]
        try #require(await eventually(step: { panel.settle() }) {
            labels.allSatisfy { panel.slider($0)?.isEnabled == true }
        }, "\(panel.elements.map(\.label))")
        for label in labels {
            #expect(panel.field(label)?.isEnabled == true)
            #expect(panel.slider(label)?.help.isEmpty == false)
        }
        let id = layer.id
        let before = session.history.entries.count
        try #require(panel.step("Vector mask feather", up: true))
        try #require(await eventually(step: { panel.settle() }) { session.history.entries.count == before + 1 })
        #expect(session.document.layer(id)?.vectorMask?.adjustments.feather == 1)
        session.undo()
        try #require(await eventually(step: { panel.settle() }) { panel.slider("Vector mask feather")?.value == "0" })
        session.setLocks(id, .pixels)
        try #require(await eventually(step: { panel.settle() }) {
            labels.allSatisfy { panel.slider($0)?.isEnabled == false }
        })
        let locked = session.history.current.id
        session.setMaskAdjustment(.feather, value: 5, for: id, vector: true, commit: true)
        #expect(session.history.current.id == locked)
    }
}
