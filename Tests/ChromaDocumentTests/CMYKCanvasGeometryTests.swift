import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct CMYKCanvasGeometryTests {
    private func session(_ doc: ChromaCore.Document) -> EditorSession {
        let app = AppModel(swatchDefaults: TestDefaults.make("ink-geometry"))
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("ink-geometry-profiles")), files: [])
        return EditorSession(document: doc, name: "Ink geometry", app: app)
    }

    @Test(arguments: CMYKFormat.allCases, [true, false])
    func selectionCropKeepsExactSamplesAndGeometry(format: CMYKFormat, deletePixels: Bool) throws {
        let side = Tile.size
        let size = IntSize(width: side + 12, height: side + 14)
        let rect = IntRect(x: 3, y: 5, width: side + 4, height: side + 4)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        var raster = CMYKRaster(format: format, at: .init(x: 5, y: 7))
        let covered = CMYKSample(ink: SIMD4(format.maximum - 7, 67, 17, 231), alpha: format.maximum - 3)
        let hidden = CMYKSample(ink: SIMD4(23, format.maximum - 1, 71, 19), alpha: 0)
        let points: [IntPoint] = [.init(x: 5, y: 7), .init(x: side + 5, y: 7), .init(x: side + 8, y: 7),
                                  .init(x: -1, y: 7), .init(x: -side - 1, y: 7)]
        for (i, p) in points.enumerated() {
            raster.edit(IntRect(origin: p, size: .init(width: 1, height: 1))) { _, _ in i.isMultiple(of: 2) ? covered : hidden }
        }
        var layer = Layer(name: "Hidden, locked ink", content: .inks(raster))
        layer.locks = .all
        layer.isVisible = false
        let maskSize = IntSize(width: 4, height: 4)
        var mask = LayerMask(size: maskSize, fill: 17, origin: .init(x: 1, y: 4))
        mask.isLinked = false
        if format == .cmyk16 {
            mask.setWordBuffer(GrayMask16(size: maskSize, data: (0..<16).map { UInt16(10003 + 317 * $0) }))
        }
        layer.mask = mask
        let path = rectanglePath(x: 2, y: 4, width: 10, height: 10)
        layer.vectorMask = VectorMask(path: path, isLinked: false)
        doc.layers = [Layer.group("Inks", children: [layer])]
        doc.setActiveLayer(layer.id)
        doc.workPath = rectanglePath(x: 2, y: 4, width: 10, height: 10)
        doc.paths = [path]
        doc.guides = [Guide(orientation: .vertical, position: 8)]
        doc.slices = [Slice(rect: .init(x: 1, y: 4, width: 5, height: 6))]
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 8.5, y: 9.5))]
        doc.selection = Selection(rect: rect, canvas: size)

        let s = session(doc)
        s.options.selection.deleteCroppedPixels = deletePixels
        s.cropToSelection()
        let cropped = try #require(s.document.layer(layer.id)?.inkRaster)
        let shift = IntPoint(x: -3, y: -5)
        #expect(s.document.size == rect.size)
        #expect(cropped.offset == .init(x: 2, y: 2))
        #expect(cropped.tiles[.init(x: 0, y: 0)]?.storage === raster.tiles[.init(x: 0, y: 0)]?.storage)
        #expect(s.document.layer(layer.id)?.isVisible == false)
        #expect(s.document.layer(layer.id)?.locks == .all)
        for (i, p) in points.enumerated() {
            let expected: CMYKSample = deletePixels && i >= 2 ? .clear : (i.isMultiple(of: 2) ? covered : hidden)
            #expect(cropped.sample(at: p + shift) == expected)
        }
        let moved = try #require(s.document.layer(layer.id)?.mask)
        #expect(moved.origin == (deletePixels ? .zero : IntPoint(x: -2, y: -1)))
        #expect(moved.size == (deletePixels ? IntSize(width: 2, height: 3) : maskSize))
        let maskCode: UInt16 = format == .cmyk16 ? 10003 + 6 * 317 : 17 * 257
        #expect(moved.code(atDocument: .zero) == maskCode)
        #expect(s.document.layer(layer.id)?.vectorMask?.transform == CGAffineTransform(translationX: -3, y: -5))
        #expect(s.document.workPath?.subpaths.first?.anchors.first?.point == CGPoint(x: -1, y: -1))
        #expect(s.document.paths.first?.subpaths.first?.anchors.first?.point == CGPoint(x: -1, y: -1))
        #expect(s.document.guides.first?.position == 5)
        #expect(s.document.slices.first?.rect == IntRect(x: 0, y: 0, width: 3, height: 5))
        #expect(s.document.colorSamplers.first?.location == CGPoint(x: 5.5, y: 4.5))
        #expect(s.document.selection?.bounds == s.document.bounds)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.layer(layer.id)?.inkRaster?.sample(at: points[2]) == covered)
        #expect(s.document.size == size)
        s.redo()
        #expect(s.document.layer(layer.id)?.inkRaster?.tiles[.init(x: 0, y: 0)]?.storage === cropped.tiles[.init(x: 0, y: 0)]?.storage)

        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(s.document, to: url)
        let reopened = try DocumentIO.read(from: url)
        #expect(reopened.size == rect.size)
        #expect(reopened.layer(layer.id)?.mask?.wordBuffer == moved.wordBuffer)
        #expect(reopened.layer(layer.id)?.vectorMask == s.document.layer(layer.id)?.vectorMask)
        let newSize = IntSize(width: side + 16, height: side + 4)
        let extended = ImageOps.resizeCanvas(reopened, to: newSize, anchor: .top, fill: nil)
        let revealed = try #require(extended.layer(layer.id)?.inkRaster)
        #expect(extended.size == newSize)
        #expect(revealed.sample(at: .init(x: 2, y: 2)) == (deletePixels ? .clear : hidden))
        #expect(revealed.sample(at: .init(x: side + 11, y: 2)) == (deletePixels ? .clear : covered))
    }

    @Test(arguments: CMYKFormat.allCases)
    func canvasAnchorsAndPropertiesExtendNativeBackground(format: CMYKFormat) throws {
        let size = IntSize(width: 14, height: 10)
        let newSize = IntSize(width: 19, height: 13)
        let color = CMYKSample(ink: SIMD4(13, format.maximum - 11, 55, 133), alpha: format.maximum)
        let doc = Document(size: size, inkFormat: format, profile: try .generic(), background: color)
        let shifts: [IntPoint] = [.zero, .init(x: 2, y: 0), .init(x: 5, y: 0),
                                  .init(x: 0, y: 1), .init(x: 2, y: 1), .init(x: 5, y: 1),
                                  .init(x: 0, y: 3), .init(x: 2, y: 3), .init(x: 5, y: 3)]
        for (anchor, shift) in zip(Anchor.allCases, shifts) {
            let s = session(doc)
            s.resizeCanvas(to: newSize, anchor: anchor, interfaceFill: .white)
            let r = try #require(s.document.layers.first?.inkRaster)
            try #require(s.document.size == newSize)
            #expect(s.document.layers.map(\.id) == doc.layers.map(\.id))
            #expect(r.offset == shift)
            for y in 0..<newSize.height {
                for x in 0..<newSize.width {
                    let p = IntPoint(x: x, y: y)
                    let inside = x >= shift.x && x < shift.x + 14 && y >= shift.y && y < shift.y + 10
                    #expect(r.sample(at: p) == (inside ? color : .paper(format)))
                }
            }
        }
        let s = session(doc)
        s.setCanvasOrientation(portrait: true)
        #expect(s.document.size == IntSize(width: 10, height: 14))
        #expect(s.document.layers.first?.inkRaster?.sample(at: .zero) == color)
        s.resizeCanvasCentered(to: s.document.size)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.size == size)
        s.redo()
        #expect(s.document.size == IntSize(width: 10, height: 14))

        var clear = doc
        clear.layers[0].locks = []
        let custom = RGBA(r: 0.23, g: 0.64, b: 0.57, a: 1)
        let profile = try #require(doc.cmykProfile)
        let ink = try profile.separating(custom, from: .sRGB, format: format)
        let customSession = session(clear)
        customSession.resizeCanvas(to: newSize, anchor: .topLeft, interfaceFill: custom)
        #expect(customSession.document.layers.first?.name == "Canvas Fill")
        #expect(customSession.document.layers.first?.inkRaster?.sample(at: .init(x: 15, y: 11)) == ink)
        #expect(customSession.document.layers.first?.inkRaster?.sample(at: .zero) == .clear)
    }

    @Test(arguments: CMYKFormat.allCases)
    func trimUsesEffectiveCoverageAndMergedColor(format: CMYKFormat) throws {
        let side = Tile.size
        let size = IntSize(width: side + 5, height: 37)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let covered = IntRect(x: side - 5, y: 7, width: 8, height: 9)
        var raster = CMYKRaster(format: format, at: .init(x: 1, y: -3))
        raster.fill(covered, with: .black(format))
        raster.fill(.init(x: 1, y: 1, width: 3, height: 3), with: .init(ink: SIMD4(repeating: 11), alpha: 0))
        raster.fill(.init(x: 3, y: 30, width: 3, height: 3), with: .black(format))
        var paint = Layer(name: "Ink", content: .inks(raster))
        var mask = LayerMask(size: covered.size, fill: 255, origin: covered.origin)
        mask.defaultValue = 0
        paint.mask = mask
        var group = Layer.group("Group", children: [paint])
        group.opacity = 0.001 // Coverage remains positive, including below one native code.
        group.vectorMask = VectorMask(path: rectanglePath(x: side - 10, y: 4, width: 20, height: 21))
        var hidden = Layer(name: "Hidden", content: .inks(raster))
        hidden.isVisible = false
        doc.layers = [hidden, group]
        let s = session(doc)
        s.trimTransparent()
        #expect(s.document.size == covered.size)
        #expect(s.document.layer(paint.id)?.inkRaster?.sample(at: .zero) == .black(format))
        let history = s.history.entries.count
        s.trimTransparent()
        #expect(s.history.entries.count == history)
        s.undo()
        #expect(s.document.size == size)
        s.redo()
        #expect(s.document.size == covered.size)

        var paper = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
        paper.layers.append(group)
        #expect(ImageOps.trim(paper, transparent: false).size == covered.size)
        #expect(ImageOps.trim(paper).size == size)
    }

    /// Select All and Crop removes what hangs over the edges, as it does in other modes.
    @Test(arguments: CMYKFormat.allCases)
    func croppingToTheWholeCanvasDeletesInkOutsideIt(format: CMYKFormat) throws {
        let size = IntSize(width: 20, height: 12)
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
        doc.layers[0].withInks { $0.fill(IntRect(x: 15, y: 2, width: 12, height: 5), with: .black(format)) }
        doc.selection = Selection(rect: doc.bounds, canvas: size)
        let s = session(doc)
        s.cropToSelection()
        let raster = try #require(s.document.layers[0].inkRaster)
        #expect(raster.sample(at: IntPoint(x: 19, y: 3)) == .black(format) && raster.sample(at: IntPoint(x: 20, y: 3)) == .clear)
        s.undo()
        #expect(s.document.layers[0].inkRaster?.sample(at: IntPoint(x: 20, y: 3)) == .black(format))
    }

    /// A crop inside one tile clears the ink on all four sides of it.
    @Test(arguments: CMYKFormat.allCases)
    func aCropInsideATileClearsEverySide(format: CMYKFormat) throws {
        let size = IntSize(width: 40, height: 30)
        let rect = IntRect(x: 7, y: 5, width: 11, height: 9)
        let doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        let raster = try #require(ImageOps.crop(doc, to: rect).layers[0].inkRaster)
        for y in -5..<25 {
            for x in -7..<33 {
                let inside = x >= 0 && x < 11 && y >= 0 && y < 9
                #expect(raster.sample(at: IntPoint(x: x, y: y)) == (inside ? .black(format) : .clear))
            }
        }
    }

    /// The corners alone don't say that the image reaches the edges, and empty areas differ from a filled corner.
    @Test func trimReadsPastTheCorners() throws {
        let side = Tile.size
        let size = IntSize(width: side * 3, height: side)
        var doc = Document(size: size, inkFormat: .cmyk8, profile: try .generic())
        var raster = CMYKRaster(format: .cmyk8)
        raster.fill(IntRect(x: 0, y: 0, width: side, height: side), with: .black(.cmyk8))
        doc.layers = [Layer(name: "Ink", content: .inks(raster))]
        #expect(ImageOps.trim(doc).size == IntSize(width: side, height: side))
        let rest = ImageOps.trim(doc, transparent: false)
        #expect(rest.size == IntSize(width: side * 2, height: side))
        #expect(rest.layers[0].inkRaster?.offset == IntPoint(x: -side, y: 0))
    }

    /// A new area larger than a tile still keeps the ink that was hidden there.
    @Test func aWholeTileOfHiddenInkStaysAboveTheFill() throws {
        let side = Tile.size
        var doc = Document(size: IntSize(width: side, height: side), inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        doc.layers[0].withInks { $0.fill(IntRect(x: side + 3, y: 4, width: 5, height: 5), with: .black(.cmyk8)) }
        let yellow = CMYKSample(ink: SIMD4(0, 0, 255, 0), alpha: 255)
        let out = ImageOps.resizeInkCanvas(doc, to: IntSize(width: side * 3, height: side), anchor: .left, fill: yellow)
        let raster = try #require(out.layers.first?.inkRaster)
        #expect(raster.sample(at: IntPoint(x: side + 4, y: 5)) == .black(.cmyk8))
        #expect(raster.sample(at: IntPoint(x: side + 1, y: 5)) == yellow && raster.sample(at: IntPoint(x: side * 2 + 1, y: 5)) == yellow)
    }

    @Test func propertiesShowsTheBackgroundInk() throws {
        let size = IntSize(width: 10, height: 10)
        let black = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .black(.cmyk8))
        guard case .color(let shown) = black.backgroundFill else { Issue.record("The background has no color"); return }
        #expect(max(shown.r, shown.g, shown.b) < 0.3)
        var clear = black
        clear.layers[0].withInks { $0.fill(IntRect(size: size), with: .clear) }
        #expect(clear.backgroundFill == .transparent)
    }

    /// Canvas Size fills with the swatch's own ink recipe.
    @Test func canvasSizeFillsWithTheChosenInks() throws {
        let cyan = CMYKSample(ink: SIMD4(201, 3, 5, 7), alpha: 255), blue = CMYKSample(ink: SIMD4(190, 150, 11, 2), alpha: 255)
        let size = IntSize(width: 10, height: 10), larger = IntSize(width: 14, height: 10)
        for (swatch, expected) in [(ColorTarget.foreground, cyan), (.background, blue)] {
            var doc = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
            doc.foregroundInk = cyan
            doc.backgroundInk = blue
            let s = session(doc)
            s.resizeCanvas(to: larger, anchor: .left, swatch: swatch)
            #expect(s.document.layers.first?.inkRaster?.sample(at: IntPoint(x: 12, y: 5)) == expected)
        }
    }

    /// Resampling isn't available, and a refused flip leaves the guides where the plates are.
    @Test func aRefusedFlipMovesNothing() throws {
        var doc = Document(size: IntSize(width: 20, height: 12), inkFormat: .cmyk8, profile: try .generic(), background: .black(.cmyk8))
        doc.guides = [Guide(orientation: .vertical, position: 3)]
        #expect(ImageOps.flipCanvas(doc, horizontal: true).guides == doc.guides)
    }

    /// Ink kept outside the canvas comes back in front of the color that fills the new area.
    @Test(arguments: CMYKFormat.allCases)
    func theFillGoesUnderInkKeptOutside(format: CMYKFormat) throws {
        let size = IntSize(width: 20, height: 12)
        let half = CMYKSample(ink: SIMD4(format.maximum, 0, 0, 0), alpha: format == .cmyk8 ? 128 : 32896)
        let hidden = CMYKSample(ink: SIMD4(0, 0, 0, format.maximum), alpha: 0)
        var doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
        doc.layers[0].withInks {
            $0.fill(IntRect(x: 20, y: 0, width: 2, height: 12), with: .black(format))
            $0.fill(IntRect(x: 22, y: 0, width: 2, height: 12), with: half)
            $0.fill(IntRect(x: 24, y: 0, width: 2, height: 12), with: hidden)
        }
        let yellow = CMYKSample(ink: SIMD4(0, 0, format.maximum, 0), alpha: format.maximum)
        let out = ImageOps.resizeInkCanvas(doc, to: IntSize(width: 30, height: 12), anchor: .left, fill: yellow)
        let raster = try #require(out.layers.first?.inkRaster)
        func sample(_ x: Int) -> CMYKSample { raster.sample(at: IntPoint(x: x, y: 5)) }
        #expect(out.layers.count == 1 && sample(19) == .paper(format) && sample(20) == .black(format))
        let mixed = sample(22)
        #expect(mixed.alpha == format.maximum && abs(Int(mixed.ink.x) - Int(half.alpha)) <= 1
                && abs(Int(mixed.ink.z) - Int(format.maximum - half.alpha)) <= 1 && mixed.ink.w == 0)
        #expect(sample(24) == yellow && sample(29) == yellow)
    }

    @Test(arguments: CMYKFormat.allCases)
    func cropFrameAppliesAfterLayerCommandsAndResetsAfterCanvasSize(format: CMYKFormat) throws {
        let size = IntSize(width: 64, height: 48)
        let doc = Document(size: size, inkFormat: format, profile: try .generic(), background: .black(format))
        let s = session(doc)
        s.viewport = Viewport(zoom: 4, center: CGPoint(x: 32, y: 24))
        s.setActiveTool(.crop)
        let crop = try #require(s.activeTool as? CropTool)
        func drawFrame() {
            let a = ToolEvent(location: .zero, modifiers: .control)
            let b = ToolEvent(location: CGPoint(x: 11, y: 9), modifiers: .control)
            crop.mouseDown(a, s)
            crop.mouseDragged(b, s)
            crop.mouseUp(b, s)
        }
        drawFrame()
        #expect(crop.hasPendingState)
        s.perform("Rename") { $0.layers[0].name = "Renamed" }
        #expect(crop.hasPendingState)
        #expect(crop.keyDown(.return, modifiers: [], s))
        #expect(s.document.size == IntSize(width: 53, height: 39))
        #expect(s.document.layers[0].name == "Renamed")
        #expect(s.document.layers[0].inkRaster?.offset == IntPoint(x: -11, y: -9))
        #expect(s.history.entries.count == 3)

        drawFrame()
        #expect(crop.hasPendingState)
        s.resizeCanvasCentered(to: size)
        let entry = s.history.current.id
        #expect(crop.keyDown(.return, modifiers: [], s))
        #expect(s.document.size == size)
        #expect(s.history.current.id == entry)
        #expect(!crop.hasPendingState)
    }

    @Test(arguments: CMYKFormat.allCases)
    func canvasSizeDialogUsesTheNativeBackgroundSwatch(format: CMYKFormat) async throws {
        _ = NSApplication.shared
        let size = IntSize(width: 16, height: 12)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let background = CMYKSample(ink: SIMD4(19, format.maximum - 91, 11, 39), alpha: format.maximum)
        doc.backgroundInk = background
        let s = session(doc)
        s.activeDialog = .canvasSize
        try #require(s.activeDialog == .canvasSize)
        let dialog = HostedPanel(DialogHost(request: .canvasSize).environment(s).environment(s.app),
                                 size: CGSize(width: 480, height: 400), hasKeyboard: true)
        defer { dialog.close() }
        #expect(await eventually { dialog.field("Width")?.isEnabled == true && dialog.button("OK")?.isEnabled == true })
        try #require(dialog.press("Top left"))
        try #require(dialog.type("23", into: "Width"))
        try #require(dialog.press("OK"))
        #expect(s.document.size == IntSize(width: 23, height: 12))
        #expect(s.document.layers.first?.name == "Canvas Fill")
        #expect(s.document.layers.first?.inkRaster?.sample(at: .init(x: 15, y: 4)) == .clear)
        #expect(s.document.layers.first?.inkRaster?.sample(at: .init(x: 16, y: 4)) == background)
        #expect(s.document.backgroundInk == background)
    }

    private func rectanglePath(x: Int, y: Int, width: Int, height: Int) -> VectorPath {
        VectorPath(name: "Outline", subpaths: [Subpath(anchors: [
            PathAnchor(CGPoint(x: x, y: y)), PathAnchor(CGPoint(x: x + width, y: y)),
            PathAnchor(CGPoint(x: x + width, y: y + height)), PathAnchor(CGPoint(x: x, y: y + height))
        ], isClosed: true)])
    }
}
