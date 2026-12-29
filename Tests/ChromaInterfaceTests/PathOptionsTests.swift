import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct PathOptionsTests {
    private let size = IntSize(width: 200, height: 120)

    private func rectangle(_ rect: CGRect) -> Subpath {
        Subpath(anchors: [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)
        ].map { PathAnchor($0) }, isClosed: true)
    }

    private func fixture(_ contours: [Subpath], format: PixelFormat = .rgba8,
                         configure: (inout ChromaCore.Document) -> Void = { _ in }) -> EditorSession {
        let defaults = TestDefaults.make("path-options")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        var doc = ChromaCore.Document(size: size, pixelFormat: format, background: .clear)
        doc.editPath(VectorPath(name: "Work Path", subpaths: contours))
        configure(&doc)
        return EditorSession(document: doc, name: "Path options", app: app)
    }

    @Test(arguments: [ToolID.directSelection, .pathSelection])
    func arrowsTranslateSelectedGeometryAndFollowMoveHistory(tool: ToolID) throws {
        var first = rectangle(CGRect(x: 20, y: 20, width: 40, height: 30))
        first.anchors[0].outHandle.x += 5
        let second = rectangle(CGRect(x: 80, y: 20, width: 40, height: 30))
        let session = fixture([first, second])
        session.viewport = Viewport(zoom: 3, center: .zero, rotation: .pi / 2)
        session.setActiveTool(tool)
        let active = session.activeTool
        #expect(!active.keyDown(.right, modifiers: [], session))
        let start = ToolEvent(location: first.anchors[0].point)
        active.mouseDown(start, session)
        #expect(!active.keyDown(.right, modifiers: [], session))
        active.mouseUp(start, session)

        #expect(active.keyDown(.right, modifiers: [], session))
        #expect(active.keyDown(.down, modifiers: .shift, session))
        let actual = try #require(session.document.activePath)
        let moved = actual.subpaths[0]
        #expect(moved.anchors[0].point == CGPoint(x: 21, y: 30))
        #expect(moved.anchors[0].outHandle == CGPoint(x: 26, y: 30))
        #expect(moved.anchors[1].point == (tool == .directSelection ? CGPoint(x: 60, y: 20) : CGPoint(x: 61, y: 30)))
        #expect(actual.subpaths[1] == second)
        #expect(session.history.currentIndex == 2)

        active.mouseDown(ToolEvent(location: moved.anchors[0].point), session)
        let dragged = ToolEvent(location: CGPoint(x: 29, y: 37))
        active.mouseDragged(dragged, session)
        #expect(!active.keyDown(.left, modifiers: [], session))
        session.undo()
        active.mouseUp(dragged, session)
        #expect(session.document.activePath == actual)
        session.undo()
        #expect(session.document.activePath?.subpaths[0].anchors[0].point == CGPoint(x: 21, y: 20))
        #expect(!active.keyDown(.left, modifiers: [], session))
        session.redo()
        #expect(session.document.activePath == actual)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func hostedDialogsExposeDefaultsAndDisabledReasons(scheme: ColorScheme) async throws {
        let session = fixture([rectangle(CGRect(x: 20, y: 20, width: 40, height: 30))])
        let fill = HostedPanel(PathDialog(kind: .fill).environment(session).environment(session.app)
            .environment(\.colorScheme, scheme), size: CGSize(width: 400, height: 450), hasKeyboard: true)
        defer { fill.close() }
        func checkbox(_ name: String, in panel: HostedPanel) -> HostedPanel.Element? {
            panel.elements.first { $0.label == name }
        }
        #expect(await eventually(step: { fill.settle() }) { fill.field("Feather radius")?.value.contains("0") == true })
        let antialias = checkbox("Anti-aliased", in: fill)
        func preserve() -> HostedPanel.Element? { checkbox("Preserve transparency", in: fill) }
        #expect(antialias?.isChecked == true)
        #expect(preserve()?.isChecked == false)
        #expect(preserve()?.isEnabled == true)

        let id = try #require(session.document.activeLayerID)
        session.perform("Lock transparency") { $0.updateLayer(id) { $0.locks.insert(.transparency) } }
        fill.settle()
        #expect(preserve()?.isChecked == true)
        #expect(preserve()?.isEnabled == false)
        #expect(preserve()?.help.contains("locked") == true)

        session.perform("Add mask") { $0.updateLayer(id) { $0.mask = LayerMask(size: size) } }
        session.paintTarget = .mask
        fill.settle()
        #expect(preserve()?.isChecked == false)
        #expect(preserve()?.isEnabled == false)
        #expect(preserve()?.help.contains("mask") == true)

        let stroke = HostedPanel(PathDialog(kind: .stroke).environment(session).environment(session.app)
            .environment(\.colorScheme, scheme), size: CGSize(width: 370, height: 260))
        defer { stroke.close() }
        #expect(await eventually(step: { stroke.settle() }) { stroke.button("OK") != nil })
        func pressure() -> HostedPanel.Element? { checkbox("Simulate pressure", in: stroke) }
        #expect(pressure()?.isChecked == false)
        #expect(pressure()?.isEnabled == true)
        session.options.paint.brush.pressureControlsSize = false
        session.options.paint.brush.pressureControlsOpacity = false
        stroke.settle()
        #expect(pressure()?.isEnabled == false)
        #expect(pressure()?.help.contains("pressure controls") == true)
    }
}

extension PathOptionsTests {
    private enum Surface: CaseIterable {
        case bytes, half, words, floats, byteMask, wordMask

        var format: PixelFormat {
            switch self {
            case .bytes, .byteMask, .wordMask: .rgba8
            case .half: .rgba16f
            case .words: .rgba16u
            case .floats: .rgba32f
            }
        }

        var hasByteCoverage: Bool { self == .bytes || self == .byteMask }
        var isMask: Bool { self == .byteMask || self == .wordMask }
    }

    @Test(arguments: Surface.allCases)
    private func fillFeatherAndAliasingMatchCoverageReferences(_ surface: Surface) throws {
        let rect = CGRect(x: 20, y: 20, width: 40, height: 40)
        let byteFeather = SelectionOps.rectangle(rect, canvas: size, antiAlias: false, feather: 4)
        func make(_ rect: CGRect) -> EditorSession {
            let session = fixture([rectangle(rect)], format: surface.format) { document in
                guard let id = document.activeLayerID else { return }
                if surface.isMask {
                    document.updateLayer(id) {
                        var mask = LayerMask(size: size, fill: 0)
                        if surface == .wordMask { mask.setWordBuffer(GrayMask16(size: size, value: 0)) }
                        $0.mask = mask
                    }
                }
                var selection = GrayBuffer(size: size)
                for y in 30..<55 {
                    for x in 10..<80 { selection[x, y] = x < 27 ? 131 : 255 }
                }
                document.selection = Selection(mask: selection)
            }
            if surface.isMask { session.paintTarget = .mask }
            return session
        }
        func read(_ session: EditorSession, _ x: Int, _ y: Int) -> Float {
            let p = IntPoint(x: x, y: y)
            if surface.isMask { return session.document.activeLayer?.mask?.coverage(atDocument: p) ?? 0 }
            return session.document.activeLayer?.raster?.pixel(atDocument: p).w ?? 0
        }

        let feathered = make(rect)
        feathered.fillPath(color: .white, feather: 4, antiAlias: false)
        for x in 13..<29 {
            // Radius 4 gives box widths 3, 3 and 5. At y=40 the vertical passes are all interior.
            var hits = 0
            for i in -1...1 {
                for j in -1...1 {
                    for k in -2...2 where x + i + j + k >= 20 { hits += 1 }
                }
            }
            let selected = x < 27 ? 131 : 255
            let expected = surface.hasByteCoverage
                ? Float(Int(byteFeather.mask[x, 40]) * selected / 255) / 255
                : Float(hits * selected) / (45 * 255)
            let tolerance: Float = surface == .half ? 0.0005 : (surface.hasByteCoverage ? 0.000001 : 0.00002)
            #expect(abs(read(feathered, x, 40) - expected) < tolerance)
        }
        #expect(read(feathered, 21, 29) == 0)
        #expect(feathered.history.current.name == "Fill Path")
        let filled = read(feathered, 20, 40)
        feathered.undo()
        #expect(read(feathered, 20, 40) == 0)
        feathered.redo()
        #expect(read(feathered, 20, 40) == filled)

        let fractional = rect.offsetBy(dx: 10.25, dy: 0)
        let aliased = make(fractional)
        aliased.fillPath(color: .white, antiAlias: false)
        let antialiased = make(fractional)
        antialiased.fillPath(color: .white)
        #expect(read(aliased, 29, 40) == 0)
        #expect(read(aliased, 30, 40) == 1)
        #expect(abs(read(antialiased, 30, 40) - 0.75) < 0.03)

        let shortcut = make(fractional)
        shortcut.app.foregroundColor = .white
        shortcut.fillActivePathWithForeground()
        #expect(try bytes(shortcut) == bytes(antialiased))
        #expect(shortcut.document.activeLayer?.mask?.buffer == antialiased.document.activeLayer?.mask?.buffer)
        #expect(shortcut.document.activeLayer?.mask?.wordBuffer == antialiased.document.activeLayer?.mask?.wordBuffer)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func preserveTransparencyHonorsPartialAlphaAndLayerLocks(_ format: PixelFormat) throws {
        let rect = CGRect(x: 20, y: 20, width: 40, height: 40)
        for locked in [false, true] {
            let session = fixture([rectangle(rect)], format: format) { document in
                guard let id = document.activeLayerID else { return }
                document.updateLayer(id) {
                    if locked { $0.locks.insert(.transparency) }
                    $0.withPixels {
                        $0.surface.fill(premultiplied: RGBA(r: 1, g: 0, b: 0, a: 0.4).premultiplied,
                                        in: IntRect(x: 23, y: 23, width: 10, height: 10))
                    }
                }
            }
            let point = IntPoint(x: 27, y: 27)
            let before = try #require(session.document.activeLayer?.raster?.pixel(atDocument: point))
            session.fillPath(color: .white, preserveTransparency: !locked)
            let after = try #require(session.document.activeLayer?.raster)
            #expect(after.pixel(atDocument: point).w == before.w)
            #expect(after.pixel(atDocument: point).y > 0.39)
            #expect(after.pixel(atDocument: IntPoint(x: 42, y: 42)).w == 0)
        }
    }

    @Test func strokePressureFollowsArcLengthAndKeepsClosedAndPointContoursFull() throws {
        func anchor(_ x: CGFloat, _ y: CGFloat) -> PathAnchor { PathAnchor(CGPoint(x: x, y: y)) }
        let contours = [Subpath(anchors: [anchor(20.5, 20.5), anchor(31.5, 20.5), anchor(180.5, 20.5)]),
                        Subpath(anchors: [anchor(20.5, 58.5), anchor(100.5, 58.5)]),
                        rectangle(CGRect(x: 127.5, y: 55.5, width: 49, height: 40)),
                        Subpath(anchors: [anchor(45.5, 96.5)])]
        func make(zoom: Double) -> EditorSession {
            let session = fixture(contours, format: .rgba16u)
            session.viewport.zoom = zoom
            session.app.foregroundColor = .white
            session.options.paint.brush = BrushSettings(diameter: 16, hardness: 1, spacing: 0.05)
            session.options.paint.brush.pressureControlsOpacity = true
            return session
        }
        let tapered = make(zoom: 0.2)
        let zoomed = make(zoom: 7)
        let normal = make(zoom: 1)
        let shortcut = make(zoom: 1)
        tapered.strokePath(with: .brush, simulatePressure: true)
        zoomed.strokePath(with: .brush, simulatePressure: true)
        normal.strokePath(with: .brush, simulatePressure: false)
        shortcut.strokeActivePath()
        #expect(try bytes(tapered) == bytes(zoomed))
        #expect(try bytes(shortcut) == bytes(normal))
        #expect(tapered.history.currentIndex == 1)
        let raster = try #require(tapered.document.activeLayer?.raster)
        func alpha(_ x: Int, _ y: Int) -> Float { raster.pixel(atDocument: IntPoint(x: x, y: y)).w }
        #expect(alpha(20, 20) < 0.06)
        #expect(alpha(60, 20) > 0.5 && alpha(60, 20) < 0.8)
        #expect(alpha(100, 20) > 0.98)
        #expect(alpha(180, 20) < 0.06)
        #expect(alpha(60, 26) < 0.1)
        #expect(alpha(100, 26) > 0.95)
        #expect(alpha(20, 58) < 0.06)
        #expect(alpha(60, 58) > 0.98)
        #expect(alpha(100, 58) < 0.06)
        #expect(alpha(127, 55) > 0.99)
        #expect(alpha(151, 55) > 0.99)
        #expect(alpha(45, 96) > 0.99)
    }

    private func bytes(_ session: EditorSession) throws -> [TileCoord: Data] {
        let raster = try #require(session.document.activeLayer?.raster)
        return raster.surface.tiles.mapValues { tile in tile.withUnsafeBytes { Data($0) } }
    }
}

extension PathOptionsTests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func defaultFillMatchesLegacyByteSelectionPipeline(_ format: PixelFormat) throws {
        let rect = CGRect(x: 20.25, y: 20.6, width: 40.5, height: 35.25)
        let session = fixture([rectangle(rect)], format: format) { document in
            var selection = GrayBuffer(size: size)
            for y in 19..<61 {
                for x in 20..<54 { selection[x, y] = UInt8(67 + x * 3) }
            }
            document.selection = Selection(mask: selection)
        }
        let color = RGBA(r: 0.16, g: 0.92, b: 0.72, a: 0.63)
        var expected = try #require(session.document.activeLayer?.raster)
        let path = try #require(session.document.activePath)
        var area = try #require(PathOps.selection(from: path, canvas: size, feather: 0, antiAlias: true,
                                                  combining: nil, mode: .replace))
        area.combine(try #require(session.document.selection), mode: .intersect)
        PixelOps.fill(&expected, canvas: size, selection: area, color: session.document.constrainColor(color), opacity: 0.77)
        session.fillPath(color: color, opacity: 0.77)
        let actualBytes = try bytes(session)
        let expectedBytes = expected.surface.tiles.mapValues { $0.withUnsafeBytes { Data($0) } }
        #expect(actualBytes == expectedBytes)
    }

    @Test(arguments: [ColorMode.grayscale, .lab])
    func featheredFillWorksInNonRGBWorkingSpaces(_ mode: ColorMode) throws {
        let rect = CGRect(x: 20, y: 20, width: 40, height: 35)
        let session = fixture([rectangle(rect)], format: .rgba32f) {
            $0.convertColorMode(to: mode, depth: .thirtyTwo)
        }
        #expect(session.document.colorMode == mode)
        session.fillPath(color: RGBA(white: 0.7), feather: 4)
        let raster = try #require(session.document.activeLayer?.raster)
        #expect(raster.pixel(atDocument: IntPoint(x: 19, y: 30)).w > 0)
        #expect(raster.pixel(atDocument: IntPoint(x: 40, y: 30)).w == 1)
    }

    @Test(arguments: [false, true])
    func pathPaintRefusesHiddenAndLockedLayers(hidden: Bool) throws {
        let contour = rectangle(CGRect(x: 20, y: 20, width: 40, height: 35))
        let session = fixture([contour]) { document in
            guard let id = document.activeLayerID else { return }
            document.updateLayer(id) {
                if hidden { $0.isVisible = false } else { $0.locks.insert(.pixels) }
            }
        }
        let path = try #require(session.document.activePath)
        let message = hidden ? "hidden" : "locked"
        session.fillPath(color: .white, feather: 4)
        #expect(session.statusMessage?.contains(message) == true)
        PathOps.stroke(path, in: session, with: .brush, simulatePressure: true)
        #expect(session.statusMessage?.contains(message) == true)
        #expect(session.history.currentIndex == 0)
        #expect(try bytes(session).isEmpty)
    }

    @Test func invalidOptionsAndZeroOpacityDoNotCommit() throws {
        let contour = rectangle(CGRect(x: 20, y: 20, width: 40, height: 35))
        let session = fixture([contour]) { document in
            guard let id = document.activeLayerID else { return }
            document.updateLayer(id) { $0.mask = LayerMask(size: size) }
        }
        let path = try #require(session.document.activePath)
        session.paintTarget = .mask
        PathOps.fill(path, in: session, color: .black, opacity: 1, blendMode: .normal, preserveTransparency: true)
        #expect(session.statusMessage?.contains("mask") == true)
        session.paintTarget = .pixels
        session.fillPath(color: .white, opacity: 0, feather: 4)
        session.options.paint.brush.pressureControlsSize = false
        session.options.paint.brush.pressureControlsOpacity = false
        session.strokePath(with: .brush, simulatePressure: true)
        #expect(session.statusMessage?.contains("pressure controls") == true)
        #expect(session.history.currentIndex == 0)
        #expect(try bytes(session).isEmpty)
    }
}
