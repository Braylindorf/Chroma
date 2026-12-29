import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct MaskAdjustmentsWorkflowTests {
    private typealias F = VectorMaskFixture

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func ungroupKeepsHideAll(_ format: PixelFormat) throws {
        let white = PixelBuffer(width: F.size.width, height: F.size.height, fill: .white)
        let child = Layer.pixels("White", buffer: white, format: format)
        let group = Layer.group("Group", children: [child])
        let s = F.session(ChromaCore.Document(size: F.size, pixelFormat: format, layers: [group]))
        s.addMask(group.id, .hideAll)
        let mask = try #require(s.document.activeLayer?.mask)
        let before = s.history.current.id
        try #require(try F.canvas(s).isFullyTransparent)

        try F.choose("Ungroup Layers", s, group.id)
        #expect(s.document.layers.map(\.id) == [child.id])
        #expect(s.document.activeLayer?.mask?.identity == mask.identity)
        #expect(try F.canvas(s).isFullyTransparent)
        s.undo()
        #expect(s.history.current.id == before)
        #expect(s.document.layer(group.id)?.mask?.identity == mask.identity)
        #expect(s.document.layer(child.id)?.mask == nil)
        s.redo()
        #expect(s.document.layer(child.id)?.mask?.identity == mask.identity)
    }

    @Test func ungroupKeepsAdjustedMasksThroughReopen() throws {
        let child = F.pixels("Subject")
        var group = Layer.group("Group", children: [child])
        var mask = LayerMask(size: IntSize(width: 16, height: 20), fill: 0, origin: IntPoint(x: 12, y: 8))
        mask.setWordBuffer(GrayMask16(size: mask.size, value: 32_769))
        mask.isLinked = false
        mask.adjustments = MaskAdjustments(density: 0.8, feather: 2)
        group.mask = mask
        group.vectorMask = try F.vectorMask()
        group.layerMaskHidesEffects = true
        group.vectorMaskHidesEffects = true
        let s = F.session(try F.document(.init(mode: .rgb, depth: .sixteen), [group]))
        let before = try F.canvas(s)
        s.beginMaskPreview(for: group.id)
        s.updatePreview { $0.updateLayer(group.id) { $0.mask?.isEnabled = false } }
        s.ungroup(group.id)
        let moved = try #require(s.document.layer(child.id)?.mask)
        #expect(moved.identity == mask.identity)
        #expect(try F.canvas(s) == before)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(s.document, to: url)
        let reopened = F.session(try DocumentIO.read(from: url))
        let saved = try #require(reopened.document.activeLayer)
        let restored = try #require(saved.mask)
        #expect(restored.wordBuffer == mask.wordBuffer)
        #expect(restored.origin == mask.origin && restored.defaultValue == mask.defaultValue)
        #expect(restored.adjustments == mask.adjustments && !restored.isLinked && restored.isEnabled)
        #expect(saved.vectorMask == group.vectorMask)
        #expect(saved.layerMaskHidesEffects && saved.vectorMaskHidesEffects)
        #expect(try F.canvas(reopened) == before)
    }

    @Test func ungroupRefusesToDiscardOrReshapeAMask() throws {
        let child = F.pixels("Child")
        var masked = child, styled = child, clipped = child, dissolved = child
        masked.mask = LayerMask(size: F.size)
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        styled.style = style
        clipped.isClippingMask = true
        dissolved.blendMode = .dissolve
        var styledGroup = Layer.group("Styled", children: [child])
        styledGroup.style = style
        var faded = Layer.group("Faded", children: [child])
        faded.opacity = 0.5
        for var group in [Layer.group("Empty"), .group("Many", children: [child, F.pixels("Other")]),
                          .group("Masked", children: [masked]), .group("Shadow", children: [styled]),
                          .group("Clipped", children: [clipped]), .group("Dissolve", children: [dissolved]),
                          styledGroup, faded] {
            group.mask = LayerMask(size: F.size, fill: 0)
            let s = try F.session([F.pixels("Below"), group])
            let reason = try #require(s.availability.ungroup, "\(group.name)")
            #expect(reason.contains("mask"))
            try F.expectRefused("Ungroup Layers", s, group.id, reason)
            #expect(s.document.layer(group.id)?.mask?.identity == group.mask?.identity)
        }
    }

    @Test func ungroupCannotExposeAMaskedChildAsTheBackground() throws {
        var child = F.pixels("Locked in position")
        child.locks = .position
        var group = Layer.group("Group", children: [child])
        group.mask = LayerMask(size: F.size, fill: 128)
        var hole = F.pixels("Knockout")
        hole.knockout = .deep
        hole.fillOpacity = 0
        let s = try F.session([group, hole])
        let before = try F.canvas(s)
        try #require(before.isFullyTransparent)
        s.ungroup(group.id)
        #expect(try F.canvas(s).isFullyTransparent)
        #expect(s.document.layer(group.id)?.mask?.identity == group.mask?.identity)
    }

    @Test func ungroupKeepsSeparateMaskEdgesAtHalfSize() throws {
        // The masks cover opposite halves of one preview sample. Combining them on one
        // layer would multiply their coverage before reducing the image.
        let size = IntSize(width: 1024, height: 32)
        var child = Layer(name: "White", content: .solidColor(.white))
        child.vectorMask = try F.vectorMask(VectorPath(name: "Left", subpaths: [
            F.contour(CGRect(x: 0, y: 0, width: 9, height: 32))
        ]))
        var group = Layer.group("Right", children: [child])
        group.mask = LayerMask(size: size, origin: IntPoint(x: 9, y: 0))
        group.mask?.defaultValue = 0
        let s = F.session(ChromaCore.Document(size: size, layers: [group]))
        func edge() throws -> Float {
            try s.compositor.displayPreview(s.document, maxDimension: 512).pixels.pixel(4, 4).w
        }
        let before = try edge()
        s.ungroup(group.id)
        #expect(try edge() == before)
        #expect(s.document.layer(group.id)?.mask?.identity == group.mask?.identity)
    }

    @Test(arguments: [false, true])
    func ungroupKeepsTheGradientFrame(alignWithLayer: Bool) throws {
        let fill = GradientFill(angle: 0, alignWithLayer: alignWithLayer)
        let child = Layer(name: "Gradient", content: .gradientFill(fill))
        var group = Layer.group("Left", children: [child])
        group.mask = LayerMask(size: IntSize(width: 32, height: 48))
        group.mask?.defaultValue = 0
        let s = try F.session([group])
        let before = try F.canvas(s).pixel(16, 8)
        s.ungroup(group.id)
        #expect(try F.canvas(s).pixel(16, 8) == before)
        #expect(s.document.activeLayerID == (alignWithLayer ? group.id : child.id))
    }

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
