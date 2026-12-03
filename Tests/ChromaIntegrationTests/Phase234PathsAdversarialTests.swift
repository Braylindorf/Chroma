import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for the six Pen tools, Path Selection, Direct Selection,
/// and all Paths panel / session commands (`EditorSession+Paths.swift`, `EditorSession+PathsPanel.swift`).
@MainActor
@Suite(.serialized) struct Phase234PathsAdversarialTests {
    static let allPathTools: [ToolID] = [
        .pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint,
        .pathSelection, .directSelection,
    ]

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 100, height: 100),
                             background: BackgroundContents = .white,
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        let s: EditorSession
        if mode == .cmyk {
            s = try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, background: background,
                                                          colorMode: .cmyk, bitDepth: depth),
                                          profile: .generic())
        } else {
            s = app.createDocument(NewDocumentSpec(name: "Doc", size: size, background: background,
                                                   colorMode: mode, bitDepth: depth))
        }
        s.viewport = Viewport(zoom: 1, center: CGPoint(x: Double(size.width) / 2, y: Double(size.height) / 2))
        s.viewSize = CGSize(width: Double(size.width), height: Double(size.height))
        return s
    }

    private func click(_ tool: any Tool, _ s: EditorSession, at p: CGPoint,
                       mods: ToolModifiers = [], clicks: Int = 1) {
        tool.mouseDown(ToolEvent(location: p, modifiers: mods, clickCount: clicks), s)
        tool.mouseUp(ToolEvent(location: p, modifiers: mods, clickCount: clicks), s)
    }

    private func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint,
                      mods: ToolModifiers = [], mid: [CGPoint] = []) {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods), s)
        for m in mid { tool.mouseDragged(ToolEvent(location: m, modifiers: mods), s) }
        tool.mouseDragged(ToolEvent(location: b, modifiers: mods), s)
        tool.mouseUp(ToolEvent(location: b, modifiers: mods), s)
    }

    private func makeClosedSquarePath(name: String = "Square", rect: CGRect = CGRect(x: 20, y: 20, width: 40, height: 40)) -> VectorPath {
        let anchors = [
            PathAnchor(CGPoint(x: rect.minX, y: rect.minY)),
            PathAnchor(CGPoint(x: rect.maxX, y: rect.minY)),
            PathAnchor(CGPoint(x: rect.maxX, y: rect.maxY)),
            PathAnchor(CGPoint(x: rect.minX, y: rect.maxY)),
        ]
        return VectorPath(name: name, subpaths: [Subpath(anchors: anchors, isClosed: true)])
    }

    // MARK: - Six Pen tools: geometry, modifiers, edge cases

    @Test func penToolDrawCloseShiftConstrainOptionHandlesAndAutoAddDelete() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        s.setActiveTool(.pen)
        let pen = s.activeTool
        let h0 = s.history.entries.count

        // Click 1: start subpath at (20, 20).
        click(pen, s, at: CGPoint(x: 20, y: 20))
        #expect(s.document.workPath?.subpaths.count == 1)
        #expect(s.document.workPath?.subpaths[0].anchors.count == 1)
        #expect(s.history.entries.count == h0 + 1)

        // Click 2 with Shift: constrain angle from (20, 20) toward (60, 23) -> horizontal (y == 20).
        click(pen, s, at: CGPoint(x: 60, y: 23), mods: .shift)
        let a1 = try #require(s.document.workPath?.subpaths[0].anchors[1])
        #expect(abs(a1.point.y - 20) < 0.01, "Shift should constrain angle to 0°: \(a1.point)")
        #expect(a1.kind == .corner)

        // Click 3 dragged: symmetric smooth handles at (60, 60) -> (70, 60).
        drag(pen, s, from: CGPoint(x: 60, y: 60), to: CGPoint(x: 70, y: 60))
        let a2 = try #require(s.document.workPath?.subpaths[0].anchors[2])
        #expect(a2.kind == .smooth)
        #expect(abs(a2.outHandle.x - 70) < 0.01 && abs(a2.inHandle.x - 50) < 0.01)

        // Click 4: press without Option, drag WITH Option -> breaks inHandle (retracted) and marks corner.
        pen.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 60)), s)
        pen.mouseDragged(ToolEvent(location: CGPoint(x: 10, y: 60), modifiers: .option), s)
        pen.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 60), modifiers: .option), s)
        let a3 = try #require(s.document.workPath?.subpaths[0].anchors[3])
        #expect(a3.kind == .corner)
        #expect(a3.inHandle == a3.point && abs(a3.outHandle.x - 10) < 0.01)

        // Close subpath by clicking anchor 0.
        click(pen, s, at: CGPoint(x: 20, y: 20))
        #expect(s.document.workPath?.subpaths[0].isClosed == true)
        #expect(s.document.workPath?.subpaths[0].anchors.count == 4)

        // Auto Add/Delete on: clicking midpoint of segment 0->1 inserts an anchor.
        app.toolOptions.path.autoAddDelete = true
        click(pen, s, at: CGPoint(x: 40, y: 20))
        #expect(s.document.workPath?.subpaths[0].anchors.count == 5)

        // Auto Add/Delete on: clicking that inserted anchor deletes it.
        click(pen, s, at: CGPoint(x: 40, y: 20))
        #expect(s.document.workPath?.subpaths[0].anchors.count == 4)

        // Auto Add/Delete off: clicking an existing anchor starts a NEW subpath instead of deleting.
        app.toolOptions.path.autoAddDelete = false
        click(pen, s, at: CGPoint(x: 20, y: 20))
        #expect(s.document.workPath?.subpaths.count == 2)
    }

    @Test func freeformPenOpenClosedSingleClickAndExtremeCurveFit() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        s.setActiveTool(.freeformPen)
        let tool = s.activeTool
        let h0 = s.history.entries.count

        // Click without dragging: 0 history steps, no empty subpath.
        click(tool, s, at: CGPoint(x: 30, y: 30))
        #expect(s.history.entries.count == h0)
        #expect(s.document.workPath == nil)

        // Open trace with extreme NaN curveFit clamps safely without crashing.
        app.toolOptions.path.curveFit = .nan
        drag(tool, s, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 80, y: 10),
             mid: [CGPoint(x: 30, y: 30), CGPoint(x: 55, y: 30)])
        #expect(s.document.workPath?.subpaths.count == 1)
        #expect(s.document.workPath?.subpaths[0].isClosed == false)
        #expect((s.document.workPath?.subpaths[0].anchors.count ?? 0) >= 2)

        // Closed loop: end near start closes the fitted subpath.
        app.toolOptions.path.curveFit = 1.0
        drag(tool, s, from: CGPoint(x: 50, y: 20), to: CGPoint(x: 51, y: 21),
             mid: [CGPoint(x: 80, y: 20), CGPoint(x: 80, y: 80), CGPoint(x: 20, y: 80), CGPoint(x: 20, y: 20)])
        #expect(s.document.workPath?.subpaths.count == 2)
        #expect(s.document.workPath?.subpaths[1].isClosed == true)
    }

    @Test func curvaturePenCreateMoveDoubleClickToggleAndClose() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        s.setActiveTool(.curvaturePen)
        let tool = s.activeTool

        click(tool, s, at: CGPoint(x: 20, y: 50))
        click(tool, s, at: CGPoint(x: 50, y: 20))
        click(tool, s, at: CGPoint(x: 80, y: 50))
        let sub = try #require(s.document.workPath?.subpaths.first)
        #expect(sub.anchors.count == 3)
        #expect(sub.anchors[1].kind == .smooth)
        #expect(sub.anchors[1].hasInHandle && sub.anchors[1].hasOutHandle)

        // Double-click smooth anchor 1 converts it to a corner (retracted handles).
        click(tool, s, at: CGPoint(x: 50, y: 20), clicks: 2)
        let afterFirstToggle = try #require(s.document.workPath?.subpaths.first?.anchors[1])
        #expect(afterFirstToggle.kind == .corner)
        #expect(!afterFirstToggle.hasInHandle && !afterFirstToggle.hasOutHandle)

        // Double-clicking a corner anchor in Curvature Pen should toggle it back to smooth.
        click(tool, s, at: CGPoint(x: 50, y: 20), clicks: 2)
        let afterSecondToggle = try #require(s.document.workPath?.subpaths.first?.anchors[1])
        #expect(afterSecondToggle.kind == .smooth)
        #expect(afterSecondToggle.hasInHandle && afterSecondToggle.hasOutHandle)
    }

    @Test func addDeleteConvertAnchorPointAndEmptyClicks() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        let sq = makeClosedSquarePath()
        s.perform("Seed Path") { $0.editPath(sq) }

        // Add Anchor Point on empty canvas gives message and 0 history steps.
        s.setActiveTool(.addAnchorPoint)
        let h0 = s.history.entries.count
        s.statusMessage = nil
        click(s.activeTool, s, at: CGPoint(x: 5, y: 5))
        #expect(s.history.entries.count == h0)
        #expect(s.statusMessage != nil)

        // Click midpoint of straight top edge (40, 20): splits segment cleanly.
        click(s.activeTool, s, at: CGPoint(x: 40, y: 20))
        #expect(s.document.activePath?.subpaths[0].anchors.count == 5)
        let added = try #require(s.document.activePath?.subpaths[0].anchors[1])
        #expect(abs(added.point.x - 40) < 0.5 && abs(added.point.y - 20) < 0.5)

        // Inserting on a straight segment preserves the retracted handles.
        #expect(added.kind == .corner && !added.hasInHandle && !added.hasOutHandle)

        // Convert Point on a genuine corner anchor (20, 20): dragging pulls symmetric smooth handles.
        s.setActiveTool(.convertPoint)
        drag(s.activeTool, s, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 20, y: 32))
        let smoothedCorner = try #require(s.document.activePath?.subpaths[0].anchors[0])
        #expect(smoothedCorner.kind == .smooth)
        #expect(abs(smoothedCorner.outHandle.y - 32) < 0.5 && abs(smoothedCorner.inHandle.y - 8) < 0.5)

        // Dragging an already-smooth anchor pulls a fresh symmetric tangent.
        drag(s.activeTool, s, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 32, y: 20))
        let redragged = try #require(s.document.activePath?.subpaths[0].anchors[0])
        #expect(redragged.kind == .smooth)
        #expect(abs(redragged.inHandle.x - 8) < 0.5 && abs(redragged.outHandle.x - 32) < 0.5)
        s.undo() // Restore symmetric smooth anchor at (20, 20) with in=(20,8), out=(20,32).

        // Convert Point: drag outgoing handle independently breaks smooth -> corner, leaving inHandle fixed.
        let beforeBreak = try #require(s.document.activePath?.subpaths[0].anchors[0])
        drag(s.activeTool, s, from: beforeBreak.outHandle, to: CGPoint(x: 32, y: 32))
        let broken = try #require(s.document.activePath?.subpaths[0].anchors[0])
        #expect(broken.kind == .corner)
        #expect(abs(broken.inHandle.x - 20) < 0.5 && abs(broken.inHandle.y - 8) < 0.5)
        #expect(abs(broken.outHandle.x - 32) < 0.5 && abs(broken.outHandle.y - 32) < 0.5)

        // Convert Point: click on anchor with handles retracts both handles.
        click(s.activeTool, s, at: broken.point)
        let retracted = try #require(s.document.activePath?.subpaths[0].anchors[0])
        #expect(!retracted.hasInHandle && !retracted.hasOutHandle)

        // Delete Anchor Point removes anchors down to empty subpath (removed cleanly).
        s.setActiveTool(.deleteAnchorPoint)
        click(s.activeTool, s, at: CGPoint(x: 40, y: 20))
        #expect(s.document.activePath?.subpaths[0].anchors.count == 4)
        for pt in [CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 20), CGPoint(x: 60, y: 60), CGPoint(x: 20, y: 60)] {
            click(s.activeTool, s, at: pt)
        }
        #expect(s.document.activePath?.subpaths.isEmpty == true)
    }

    @Test func pathSelectionAndDirectSelectionPickInactivePathDuplicateMarqueeAndDelete() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        let p1 = makeClosedSquarePath(name: "P1", rect: CGRect(x: 10, y: 10, width: 20, height: 20))
        let p2 = makeClosedSquarePath(name: "P2", rect: CGRect(x: 60, y: 60, width: 20, height: 20))
        s.perform("Seed Paths") { d in
            d.paths = [p1, p2]
            d.activePathID = p1.id
        }

        // Path Selection clicks interior of INACTIVE path P2 -> activates P2 without history step, and Option-drag duplicates subpath!
        s.setActiveTool(.pathSelection)
        let ps = s.activeTool
        let h0 = s.history.entries.count
        click(ps, s, at: CGPoint(x: 70, y: 70))
        #expect(s.document.activePathID == p2.id)
        #expect(s.history.entries.count == h0, "Selecting inactive path without moving should not add history")

        drag(ps, s, from: CGPoint(x: 70, y: 70), to: CGPoint(x: 70, y: 50), mods: .option)
        let afterDup = try #require(s.document.activePath)
        #expect(afterDup.subpaths.count == 2)
        #expect(abs(afterDup.subpaths[1].anchors[0].point.y - 40) < 0.5)
        #expect(s.history.entries.count == h0 + 1)

        // Delete key removes the selected duplicated subpath in one history step.
        #expect(ps.keyDown(.delete, modifiers: [], s))
        #expect(s.document.activePath?.subpaths.count == 1)
        #expect(s.history.current.name == "Delete Path Components")

        // Direct Selection: marquee-select two anchors of P2 and move them together.
        s.setActiveTool(.directSelection)
        let ds = s.activeTool
        drag(ds, s, from: CGPoint(x: 55, y: 55), to: CGPoint(x: 85, y: 65))
        let beforeMove = try #require(s.document.activePath?.subpaths[0].anchors)
        drag(ds, s, from: CGPoint(x: 60, y: 60), to: CGPoint(x: 60, y: 50))
        let afterMove = try #require(s.document.activePath?.subpaths[0].anchors)
        #expect(abs(afterMove[0].point.y - (beforeMove[0].point.y - 10)) < 0.5)
        #expect(abs(afterMove[1].point.y - (beforeMove[1].point.y - 10)) < 0.5)
        #expect(abs(afterMove[2].point.y - beforeMove[2].point.y) < 0.5, "Unselected anchor should not move")

        // Return or Escape with pointer up hides active path without adding history.
        let hBeforeHide = s.history.entries.count
        #expect(ds.keyDown(.escape, modifiers: [], s))
        #expect(s.document.activePathID == nil)
        #expect(s.history.entries.count == hBeforeHide)
    }

    // MARK: - Paths panel commands, winding, Fill Path & Stroke Path

    @Test func pathsPanelLifecycleSaveRenameDuplicateDeleteReorderAndSuggestedName() throws {
        let app = AppModel()
        let s = try makeSession(app: app)
        let wp = makeClosedSquarePath(name: "Work Path")
        s.perform("Seed Work Path") { $0.editPath(wp) }
        #expect(s.document.workPath != nil)
        #expect(s.suggestedSavedPathName == "Path 1")

        // Panel's duplicateActivePath refuses an unsaved Work Path.
        let hBeforeRefuse = s.history.entries.count
        s.statusMessage = nil
        s.duplicateActivePath()
        #expect(s.history.entries.count == hBeforeRefuse)
        #expect(s.statusMessage != nil)

        // Save Work Path with empty name -> auto-named "Path 1".
        s.savePath(name: "   ")
        #expect(s.document.workPath == nil)
        #expect(s.document.paths.map(\.name) == ["Path 1"])
        let id1 = try #require(s.document.activePathID)
        #expect(s.suggestedSavedPathName == "Path 2")

        // Rename to empty/whitespace is ignored; valid rename commits once.
        let hBeforeBadRename = s.history.entries.count
        s.renamePath(id1, to: "   ")
        #expect(s.history.entries.count == hBeforeBadRename)
        s.renamePath(id1, to: "Hero")
        #expect(s.document.paths[0].name == "Hero")
        #expect(s.history.current.name == "Rename Path")

        // Duplicate twice -> unique names "Hero copy", "Hero copy 2".
        s.duplicateActivePath()
        let id2 = try #require(s.document.activePathID)
        s.selectPath(id1)
        s.duplicateActivePath()
        let id3 = try #require(s.document.activePathID)
        #expect(s.document.paths.map(\.name) == ["Hero", "Hero copy", "Hero copy 2"])

        // Reorder with out-of-bounds indices clamps safely and records one step.
        s.movePath(id3, to: -5)
        #expect(s.document.paths.map(\.id) == [id3, id1, id2])
        #expect(s.history.current.name == "Reorder Paths")
        let hSame = s.history.entries.count
        s.movePath(id3, to: 0)
        #expect(s.history.entries.count == hSame)

        // Delete active path clears activePathID; Undo restores the deleted path.
        s.selectPath(id1)
        s.deleteActivePath()
        #expect(s.document.paths.count == 2)
        #expect(s.document.activePathID == nil)
        s.undo()
        #expect(s.document.paths.count == 3)
        #expect(s.document.path(id1)?.name == "Hero")
    }

    @Test func makeWorkPathFromDonutSelectionPreservesHoleWindingThroughMakeSelectionAndFill() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 80), background: .transparent, app: app)
        // Donut selection: outer [10,70)x[10,70), inner hole [28,52)x[28,52).
        var mask = GrayBuffer(size: s.document.size)
        for y in 10..<70 {
            for x in 10..<70 {
                let inHole = (28..<52).contains(x) && (28..<52).contains(y)
                mask[x, y] = inHole ? 0 : 255
            }
        }
        s.setSelection(Selection(mask: mask), name: "Donut")
        s.makeWorkPath(tolerance: 1.0)
        #expect(s.document.selection == nil)
        let wp = try #require(s.document.workPath)
        #expect(wp.subpaths.count == 2, "Donut should trace outer contour + inner hole contour")

        // Round-trip back to selection via nonzero winding: ring selected, hole unselected!
        s.loadActivePathAsSelection(mode: .replace, feather: 0, antiAlias: false)
        let sel = try #require(s.document.selection)
        #expect(sel.mask[16, 40] == 255, "Ring pixel should be selected")
        #expect(sel.mask[40, 40] == 0, "Hole pixel must remain unselected (opposite winding)")
        #expect(sel.mask[2, 2] == 0, "Outside pixel must remain unselected")

        // Fill Path directly (after deselecting) must also leave the hole transparent!
        s.deselect()
        s.fillPath(color: RGBA(r: 1, g: 0, b: 0, a: 1))
        let raster = try #require(s.document.activeLayer?.raster)
        #expect(raster.pixel(atDocument: IntPoint(x: 16, y: 40)).x > 0.9)
        #expect(raster.pixel(atDocument: IntPoint(x: 40, y: 40)).w < 0.05, "Fill Path must keep hole empty")
    }

    @Test func fillPathAndStrokePath8_16_32BitPrecisionAndStraightSegmentBowing() throws {
        // 1. 32-bit Float32 precision check for Fill Path and Stroke Path (straight open segment to isolate precision).
        let exactBackdrop = SIMD4<Float>(0.5003, 0.2507, 2.0005, 1.0)
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 80, height: 80), app: app)
            let layerID = try #require(s.document.activeLayerID)
            s.perform("Seed Backdrop") { d in
                let bounds = d.bounds
                d.updateLayer(layerID) { l in
                    l.withPixels { r in
                        r.surface.fill(premultiplied: depth == .thirtyTwo ? exactBackdrop : SIMD4(0.2, 0.2, 0.2, 1.0),
                                       in: bounds)
                    }
                }
                d.editPath(makeClosedSquarePath(rect: CGRect(x: 20, y: 20, width: 40, height: 40)))
            }
            // Clip with a selection covering only left half of the square [20,40).
            s.setSelection(Selection(rect: IntRect(x: 20, y: 20, width: 20, height: 40), canvas: s.document.size), name: "Clip")
            s.fillPath(color: RGBA(r: 1, g: 0, b: 0, a: 1), opacity: 0.5, blendMode: .normal)
            #expect(s.history.current.name == "Fill Path")
            let raster = try #require(s.document.layer(layerID)?.raster)
            let inside = raster.pixel(atDocument: IntPoint(x: 30, y: 40))
            let outsideSel = raster.pixel(atDocument: IntPoint(x: 50, y: 40))
            if depth == .thirtyTwo {
                let expected = SIMD4<Float>(1, 0, 0, 1) * 0.5 + exactBackdrop * 0.5
                #expect(abs(inside.x - expected.x) < 1e-5, "32-bit Fill Path rounded R: got \(inside.x) expected \(expected.x)")
                #expect(abs(inside.z - expected.z) < 1e-4, "32-bit Fill Path lost HDR B: got \(inside.z) expected \(expected.z)")
                #expect(outsideSel == exactBackdrop, "Outside selection should be untouched at 32-bit")
            } else {
                #expect(inside.x > 0.55)
                #expect(outsideSel.x < 0.25)
            }

            // Stroke Path on an open straight line with smoothing=0 verifies exact 32-bit Float32 blending!
            s.deselect()
            s.perform("Line Path") {
                $0.editPath(VectorPath(name: "Line", subpaths: [Subpath(anchors: [
                    PathAnchor(CGPoint(x: 42, y: 40)), PathAnchor(CGPoint(x: 70, y: 40)),
                ], isClosed: false)]))
            }
            app.foregroundColor = RGBA(r: 0, g: 1, b: 0, a: 1)
            app.toolOptions.paint.brush.diameter = 6
            app.toolOptions.paint.brush.hardness = 1
            app.toolOptions.paint.brush.opacity = 0.5
            app.toolOptions.paint.brush.smoothing = 0
            s.strokePath(with: .brush)
            #expect(s.history.current.name == "Stroke Path")
            let onLine = try #require(s.document.layer(layerID)?.raster?.pixel(atDocument: IntPoint(x: 56, y: 40)))
            if depth == .thirtyTwo {
                let expected = SIMD4<Float>(0, 1, 0, 1) * 0.5 + exactBackdrop * 0.5
                #expect(abs(onLine.y - expected.y) < 1e-5, "32-bit Stroke Path rounded G: got \(onLine.y) vs \(expected.y)")
                #expect(abs(onLine.z - expected.z) < 1e-4, "32-bit Stroke Path lost HDR B: got \(onLine.z) vs \(expected.z)")
            } else {
                #expect(onLine.y > 0.55)
            }
        }

        // A narrow brush follows the straight edges and corners even with its input stabilizer turned up.
        let appBow = AppModel()
        let sBow = try makeSession(size: IntSize(width: 100, height: 100), background: .transparent, app: appBow)
        sBow.perform("Square") { $0.editPath(makeClosedSquarePath(rect: CGRect(x: 20, y: 20, width: 40, height: 40))) }
        appBow.foregroundColor = RGBA(r: 1, g: 0, b: 0, a: 1)
        appBow.toolOptions.paint.brush.diameter = 2
        appBow.toolOptions.paint.brush.hardness = 1
        appBow.toolOptions.paint.brush.opacity = 1
        appBow.toolOptions.paint.brush.smoothing = 0.5
        sBow.strokePath(with: .brush)
        let rBow = try #require(sBow.document.activeLayer?.raster)
        let onEdge = rBow.pixel(atDocument: IntPoint(x: 50, y: 20))
        let bowedOutside = rBow.pixel(atDocument: IntPoint(x: 50, y: 17))
        #expect(onEdge.w > 0.8, "2px brush stroked along y=20 should cover (50,20), got alpha \(onEdge.w)")
        #expect(bowedOutside.w < 0.05, "2px brush along y=20 must NOT paint 3px outside at (50,17), got alpha \(bowedOutside.w)")
        #expect(rBow.pixel(atDocument: IntPoint(x: 59, y: 20)).w > 0.8)

        sBow.perform("Curve") {
            $0.editPath(VectorPath(name: "Curve", subpaths: [Subpath(anchors: [
                PathAnchor(CGPoint(x: 20, y: 70), out: CGPoint(x: 20, y: 98)),
                PathAnchor(CGPoint(x: 60, y: 70), in: CGPoint(x: 60, y: 98)),
            ])]))
        }
        sBow.strokePath(with: .brush)
        let curved = try #require(sBow.document.activeLayer?.raster)
        #expect(curved.pixel(atDocument: IntPoint(x: 40, y: 91)).w > 0.8)
        #expect(curved.pixel(atDocument: IntPoint(x: 40, y: 70)).w < 0.05)
    }

    @Test func strokePathWithWorkerToolsAndMaskAvailabilityConsistency() throws {
        // 1. Stroke Path with Pattern Stamp (a worker-backed tool) must actually paint and commit once!
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 80), background: .transparent, app: app)
        s.perform("Seed Path") { $0.editPath(makeClosedSquarePath(rect: CGRect(x: 20, y: 20, width: 40, height: 40))) }
        app.toolOptions.paint.patternStamp.diameter = 8
        app.toolOptions.paint.patternStamp.hardness = 1
        let h0 = s.history.entries.count
        s.strokePath(with: .patternStamp)
        #expect(s.history.entries.count == h0 + 1, "Stroke Path with Pattern Stamp should commit")
        let stroked = try #require(s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 40, y: 20)))
        #expect(stroked.w > 0.5, "Stroke Path with Pattern Stamp must paint visible pixels")

        // Fill Path paints the mask with the fill color's luma, clipped to the selection.
        let pixID = try #require(s.document.activeLayerID)
        s.addMask(pixID, .revealAll)
        s.paintTarget = .mask
        let maskBefore = try #require(s.document.layer(pixID)?.mask?.value(atDocument: IntPoint(x: 40, y: 40)))
        #expect(maskBefore == 255)
        s.setSelection(Selection(rect: IntRect(x: 30, y: 30, width: 15, height: 15), canvas: s.document.size), name: "Selection")
        let storage = s.document.layer(pixID)?.raster?.surface.storageRevision
        let fillHistory = s.history.entries.count
        app.foregroundColor = .black
        s.fillActivePathWithForeground()
        let maskAfter = try #require(s.document.layer(pixID)?.mask?.value(atDocument: IntPoint(x: 40, y: 40)))
        #expect(maskAfter < 50, "Fill Path with paintTarget == .mask should fill the layer mask, got \(maskAfter)")
        #expect(s.document.layer(pixID)?.mask?.value(atDocument: IntPoint(x: 50, y: 40)) == 255)
        #expect(s.document.layer(pixID)?.raster?.surface.storageRevision == storage)
        #expect(s.history.entries.count == fillHistory + 1)
        s.deselect()

        // Both the panel and engine support painting an adjustment layer's mask.
        s.addAdjustmentLayer(.invert)
        let adjID = try #require(s.document.activeLayerID)
        s.addMask(adjID, .revealAll)
        s.paintTarget = .mask
        app.foregroundColor = RGBA(r: 0, g: 0, b: 0, a: 1)
        app.toolOptions.paint.brush.diameter = 8
        app.toolOptions.paint.brush.hardness = 1

        let engineReason = PathOps.strokeUnavailableReason(in: s.document, target: s.paintTarget, tool: .brush)
        #expect(engineReason == nil, "Engine allows stroking an adjustment layer's mask")
        let panelReason = s.pathAvailability.stroke(with: .brush)
        #expect(panelReason == nil, "got: \(panelReason ?? "nil")")
        #expect(s.pathAvailability.strokeDialog == nil)
        s.strokeActivePath(with: .brush)
        #expect(s.document.layer(adjID)?.mask?.value(atDocument: IntPoint(x: 40, y: 20)) == 0)
        #expect(s.pathAvailability.fill == nil)
        s.fillPath(color: RGBA(r: 1, g: 0, b: 0))
        #expect(s.document.layer(adjID)?.mask?.value(atDocument: IntPoint(x: 40, y: 40)) == 76)
        s.paintTarget = .pixels
        #expect(s.pathAvailability.fill != nil && s.pathAvailability.strokeDialog != nil)

        // Visibility can change without a change to the active target or path.
        s.newLayer()
        let hiddenID = try #require(s.document.activeLayerID)
        s.setVisibility(hiddenID, false)
        let fillEngine = PathOps.fillUnavailableReason(in: s.document)
        #expect(fillEngine != nil)
        #expect(s.pathAvailability.fill == fillEngine)
        #expect(s.pathAvailability.strokeDialog == fillEngine)
        #expect(s.pathAvailability.stroke(with: .brush) == fillEngine)

        // Brush-specific target restrictions apply to the command and panel.
        s.setVisibility(hiddenID, true)
        s.addMask(hiddenID, .revealAll)
        s.paintTarget = .mask
        let hCR = s.history.entries.count
        s.statusMessage = nil
        s.strokePath(with: .colorReplacement)
        #expect(s.history.entries.count == hCR)
        let crEngine = PathOps.strokeUnavailableReason(in: s.document, target: .mask, tool: .colorReplacement)
        #expect(crEngine != nil)
        #expect(s.statusMessage == crEngine && s.pathAvailability.stroke(with: .colorReplacement) == crEngine)
        s.paintTarget = .pixels
        s.setLocks(hiddenID, .transparency)
        let beEngine = PathOps.strokeUnavailableReason(in: s.document, target: .pixels, tool: .backgroundEraser)
        #expect(beEngine != nil)
        #expect(s.pathAvailability.stroke(with: .backgroundEraser) == beEngine)
        #expect(s.pathAvailability.strokeDialog == nil)
    }

    @Test func pathToolsAndCommandsInCMYK8And16AndBitmap() throws {
        for (mode, depth) in [(ColorMode.cmyk, BitDepth.eight), (.cmyk, .sixteen), (.bitmap, .one), (.lab, .sixteen), (.grayscale, .thirtyTwo)] {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, size: IntSize(width: 64, height: 64), app: app)

            // All 8 path tools are selectable and work in every mode including CMYK 8/16.
            s.setActiveTool(.pen)
            #expect(app.activeToolID == .pen)
            click(s.activeTool, s, at: CGPoint(x: 10, y: 10))
            click(s.activeTool, s, at: CGPoint(x: 50, y: 10))
            click(s.activeTool, s, at: CGPoint(x: 50, y: 50))
            click(s.activeTool, s, at: CGPoint(x: 10, y: 50))
            click(s.activeTool, s, at: CGPoint(x: 10, y: 10))
            #expect(s.document.workPath?.subpaths.first?.isClosed == true)

            // Save path & Make Selection work in every mode including CMYK 8/16.
            s.savePath(name: "MaskPath")
            s.loadActivePathAsSelection()
            let sel = try #require(s.document.selection)
            #expect(sel.mask[30, 30] == 255)
            #expect(sel.mask[2, 2] == 0)

            // Make Work Path works in every mode including CMYK 8/16.
            s.makeWorkPath(tolerance: 1)
            #expect(s.document.workPath != nil)
            #expect(s.document.selection == nil)

            // Fill Path and Stroke Path: refused in CMYK at panel & engine; succeed in non-CMYK!
            let hBefore = s.history.entries.count
            s.statusMessage = nil
            app.foregroundColor = RGBA(r: 0, g: 0, b: 0, a: 1)
            if mode == .cmyk {
                #expect(s.pathAvailability.fill != nil)
                #expect(s.pathAvailability.stroke(with: .brush) != nil)
                s.fillPath(color: RGBA(r: 0, g: 0, b: 0, a: 1))
                #expect(s.history.entries.count == hBefore)
                #expect(s.statusMessage != nil)
                s.statusMessage = nil
                s.strokePath(with: .brush)
                #expect(s.history.entries.count == hBefore)
                #expect(s.statusMessage != nil)
            } else {
                s.fillPath(color: RGBA(r: 0, g: 0, b: 0, a: 1))
                #expect(s.history.entries.count == hBefore + 1)
                s.strokePath(with: .brush)
                #expect(s.history.entries.count == hBefore + 2)
            }
        }
    }

    @Test func pathToolInterleavingsMidGestureAndGeometryTransforms() throws {
        let app = AppModel()
        let s1 = try makeSession(size: IntSize(width: 80, height: 80), app: app)
        let s2 = try makeSession(size: IntSize(width: 80, height: 80), app: app)

        // Start a Pen drag mid-gesture (mouseDown + mouseDragged, NO mouseUp), then interleave commands.
        s1.setActiveTool(.pen)
        let pen1 = s1.activeTool
        let h0 = s1.history.entries.count
        pen1.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s1)
        pen1.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 20)), s1)
        #expect(pen1.hasPendingState)

        // Undo mid-drag cancels the drag without undoing prior history!
        s1.undo()
        #expect(!pen1.hasPendingState)
        #expect(s1.history.entries.count == h0)
        #expect(s1.document.workPath == nil)

        // Start another drag, then add layer mid-drag -> drag is discarded cleanly.
        pen1.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s1)
        pen1.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 20)), s1)
        #expect(pen1.hasPendingState)
        s1.newLayer()
        #expect(!pen1.hasPendingState)
        #expect(s1.document.workPath == nil)

        // Draw a real path in s1, ensure s2 is unaffected even when sharing AppModel.
        click(pen1, s1, at: CGPoint(x: 10, y: 10))
        click(pen1, s1, at: CGPoint(x: 50, y: 10))
        click(pen1, s1, at: CGPoint(x: 50, y: 50))
        click(pen1, s1, at: CGPoint(x: 10, y: 10))
        #expect(s1.document.workPath != nil)
        #expect(s2.document.workPath == nil)

        // Crop shifts path coordinates via mapAnnotations.
        s1.setSelection(Selection(rect: IntRect(x: 10, y: 10, width: 40, height: 40), canvas: s1.document.size), name: "CropRect")
        s1.cropToSelection()
        let croppedAnchor = try #require(s1.document.workPath?.subpaths.first?.anchors.first?.point)
        #expect(abs(croppedAnchor.x - 0) < 0.01 && abs(croppedAnchor.y - 0) < 0.01, "Crop should translate path anchors: \(croppedAnchor)")

        // Flip horizontal mirrors path coordinates.
        s1.flipCanvas(horizontal: true)
        let flippedAnchor = try #require(s1.document.workPath?.subpaths.first?.anchors.first?.point)
        #expect(abs(flippedAnchor.x - 40) < 0.01 && abs(flippedAnchor.y - 0) < 0.01)

        // 1x1 document edge case.
        let tiny = try makeSession(size: IntSize(width: 1, height: 1), app: app)
        tiny.setActiveTool(.pen)
        click(tiny.activeTool, tiny, at: CGPoint(x: 0.5, y: 0.5))
        #expect(tiny.document.workPath?.subpaths.first?.anchors.count == 1)
    }
}
