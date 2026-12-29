import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing
import Foundation

@MainActor @Suite(.serialized) struct NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func paintCommandInterleavingAndPSD(format: CMYKFormat) throws {
        let doc = Document(size: IntSize(width: 260, height: 4), inkFormat: format, profile: try .generic())
        let session = EditorSession(document: doc, name: "Plates", app: AppModel())
        let id = try #require(doc.activeLayerID)
        let rich = CMYKSample(ink: SIMD4(1,format.maximum-1,17,format.maximum), alpha: format.maximum)
        let a = ToolEvent(location: CGPoint(x: 254.5,y: 1.5))
        let b = ToolEvent(location: CGPoint(x: 258.5,y: 1.5))
        session.setActiveTool(.pencil)
        session.activeTool.mouseDown(a,session)
        session.activeTool.mouseDragged(b,session)
        session.activeTool.mouseUp(b,session)
        let before = session.document.activeLayer?.inkRaster
        #expect(before?.sample(at: a.pixel) == .black(format))
        #expect(before?.sample(at: b.pixel) == .black(format))
        session.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 5.5,y: 2.5)),session)
        session.newLayer()
        session.activeTool.mouseUp(a,session)
        #expect(session.document.layers.count == 2)
        #expect(session.document.layer(id)?.inkRaster?.sample(at: IntPoint(x: 5,y: 2)) == .black(format))
        session.setSelection(Selection(rect: IntRect(x: 255,y: 1,width: 3,height: 1), canvas: doc.size), name: "Marquee")
        session.fillInks(rich)
        session.undo()
        #expect(session.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 256,y: 1)) == .clear)
        session.redo()
        #expect(session.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 256,y: 1)) == rich)
        session.setActiveTool(.eyedropper)
        session.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 256.5,y: 1.5)),session)
        #expect(session.document.foregroundInk == rich)
        let save = session.document
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentActions.exportDocument(save, format: .psd, options: .init(), to: url)
        let file = try Data(contentsOf: url)
        #expect(file[24] == 0 && file[25] == 4)
        #expect(file[23] == format.depth.rawValue)
        let loaded = try DocumentIO.read(from: url)
        #expect(loaded.layers.count == 2)
        #expect(loaded.cmykProfile?.bytes == save.cmykProfile?.bytes)
        #expect(loaded.layers.first?.inkRaster?.sample(at: a.pixel) == .black(format))
        #expect(loaded.layers.last?.inkRaster?.sample(at: IntPoint(x: 256,y: 1)) == rich)
    }

    @Test func profileConvertIsAtomicAndUndoable() async throws {
        let input = Document(size: IntSize(width: 7,height: 3), background: RGBA(r: 0.3,g: 0.6,b: 0.4))
        let session = EditorSession(document: input, name: "RGB", app: AppModel())
        let profile = try CMYKProfile.generic()
        session.convertInks(profile: profile, format: .cmyk16)
        while session.isConvertingMode { await Task.yield() }
        let ink = try #require(session.document.activeLayer?.inkRaster)
        let sample = ink.sample(at: .zero)
        #expect(sample.alpha == 65535 && sample.ink != .zero)
        let version = try #require(ink.tiles[TileCoord(x: 0,y: 0)]?.version)
        session.assignInkProfile(try CMYKProfile(bytes: profile.bytes, origin: .assigned))
        #expect(session.document.activeLayer?.inkRaster?.tiles[TileCoord(x: 0,y: 0)]?.version == version)
        session.undo()
        session.undo()
        #expect(session.document.colorMode == .rgb)
        #expect(session.document.activeLayerID == input.activeLayerID)
        session.convertInks(profile: profile, format: .cmyk8)
        session.cancelInkConversion()
        while session.isConvertingMode { await Task.yield() }
        #expect(session.document.colorMode == .rgb)
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func commandSafetyAndProcessAdjustments(format: CMYKFormat) throws {
        _ = NSApplication.shared
        let app = AppModel()
        let profile = try CMYKProfile.generic()
        let s = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 3,height: 1), background: .transparent,
                                                          colorMode: .cmyk, bitDepth: format.depth), profile: profile)
        let scale: UInt16 = format == .cmyk16 ? 257 : 1
        let input = CMYKSample(ink: SIMD4(63,64,65,128) &* scale, alpha: format.maximum-1)
        s.fillInks(input)
        s.applyAdjustment(.posterize(levels: 4))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == CMYKSample(ink: SIMD4(0,85,85,170) &* scale, alpha: input.alpha))
        s.undo()
        s.applyAdjustment(.invert)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero).ink == SIMD4(repeating: format.maximum) &- input.ink)
        s.undo()
        let layer = try #require(s.document.activeLayerID)
        s.setLocks(layer, .pixels)
        let revision = s.structureRevision
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        s.cut(to: board)
        s.setActiveTool(.cloneStamp)
        s.applyAdjustment(.vibrance(VibranceParams()))
        #expect(s.structureRevision == revision)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == input)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func mainThreadInput() throws {
        for format in CMYKFormat.allCases {
            let doc = Document(size: IntSize(width: 6000,height: 4000), inkFormat: format, profile: try .generic(),
                               background: .paper(format))
            let s = EditorSession(document: doc, name: "Input", app: AppModel())
            s.setActiveTool(.brush)
            s.options.paint.brush.diameter = 32
            s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 250, y: 100)), s)
            var costs: [Double] = []
            for i in 0..<384 {
                let event = ToolEvent(location: CGPoint(x: 252 + 3*i, y: 100 + i/12))
                let start = DispatchTime.now().uptimeNanoseconds
                s.activeTool.mouseDragged(event, s)
                costs.append(Double(DispatchTime.now().uptimeNanoseconds - start)/1e6)
            }
            s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 1402,y: 132)), s)
            costs.sort()
            print("CMYK input \(format) 32px brush 6000x4000 n=384 p50 \(costs[192]) p95 \(costs[364]) max \(costs.last ?? 0) ms")
            #expect(costs[364] <= 1)
        }
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func nativeBucketMoveLocksAndEraser(format: CMYKFormat) async throws {
        let profile = try CMYKProfile.generic()
        let size = IntSize(width: 300,height: 20)
        let session = EditorSession(document: Document(size: size, inkFormat: format, profile: profile),
                                    name: "Tool commands", app: AppModel())
        let id = try #require(session.document.activeLayerID)
        let rich = CMYKSample(ink: SIMD4(18,7,3,format.maximum),alpha: format.maximum)
        session.setInk(rich, target: .foreground)
        session.setActiveTool(.paintBucket)
        session.activeTool.mouseDown(ToolEvent(location: .zero), session)
        session.newLayer()
        await session.waitForPendingToolEdits()
        #expect(session.document.layer(id)?.inkRaster?.sample(at: IntPoint(x: 256,y: 0)) == rich)
        session.selectLayer(id)
        session.setSelection(Selection(rect: IntRect(x: 255,y: 1,width: 2,height: 1), canvas: size), name: "Select")
        session.setActiveTool(.move)
        #expect(session.activeTool.keyDown(.right, modifiers: [], session))
        #expect(session.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 255,y: 1)) == .clear)
        #expect(session.document.selection?.bounds?.x == 256)
        session.undo()
        #expect(session.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 255,y: 1)) == rich)
        session.deselect()
        session.addMask(id, .revealAll)
        session.setActiveTool(.move)
        session.activeTool.mouseDown(ToolEvent(location: .zero, modifiers: .control), session)
        session.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: -4, y: 2), modifiers: .control), session)
        session.newLayer()
        #expect(session.document.layer(id)?.mask?.origin == IntPoint(x: -4,y: 2))
        #expect(session.document.layer(id)?.inkRaster?.offset == IntPoint(x: -4,y: 2))
        session.selectLayer(id)
        session.setLocks(id, [.transparency])
        session.setActiveTool(.eraser)
        let p = ToolEvent(location: CGPoint(x: 18.5, y: 7.5))
        session.activeTool.mouseDown(p, session)
        session.activeTool.mouseUp(p, session)
        #expect(session.document.layer(id)?.inkRaster?.sample(at: p.pixel) == .paper(format))
        session.setLocks(id, [])
        session.paintTarget = .pixels
        session.options.paint.eraserMode = .pencil
        session.activeTool.mouseDown(p, session)
        session.activeTool.mouseUp(p, session)
        #expect(session.document.layer(id)?.inkRaster?.sample(at: p.pixel) == .clear)
    }
}

extension NativeCMYKWorkflowTests {
    @Test func distinctPressProfileConvertsPlatesAndUndoRestoresExactValues() async throws {
        let source = try CMYKProfile.generic(), target = try #require(IncludedPress.entry(id: "included.fogra39")?.option().ink)
        let original = CMYKSample(ink: SIMD4(0, 0, 0, 52817), alpha: 1)
        let doc = Document(size: IntSize(width: 2,height: 1), inkFormat: .cmyk16, profile: source, background: original)
        let s = EditorSession(document: doc, name: "Press conversion", app: AppModel())
        s.assignInkProfile(target)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == original)
        s.undo()
        let reference = try InkColorTransform(sourceICC: source.bytes, destinationICC: target.bytes)
        let result = try reference.convert([0,0,0,Float(original.ink.w)/65535])
        let codes = result.map { UInt16((clamp($0,0,1)*65535).rounded()) }
        s.convertInks(profile: target, format: .cmyk16)
        while s.isConvertingMode { await Task.yield() }
        let separated = try #require(s.document.activeLayer?.inkRaster?.sample(at: .zero))
        #expect(separated.ink == SIMD4(codes[0],codes[1],codes[2],codes[3]))
        #expect(separated != original && separated.alpha == original.alpha)
        #expect(s.document.cmykProfile == target)
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == original && s.document.cmykProfile == source)
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func publicCreationConversionAndOpen(format: CMYKFormat) async throws {
        let app = AppModel()
        let size = IntSize(width: 3, height: 2)
        let created = app.createDocument(NewDocumentSpec(size: size, background: .black, colorMode: .cmyk, bitDepth: format.depth))
        #expect(ColorMode.cmyk.isEditingSupported)
        #expect(created.document.inkFormat == format)
        #expect(created.document.activeLayer?.inkRaster?.sample(at: .zero) == .black(format))
        let rich = CMYKSample(ink: SIMD4(3, 87, format.maximum-1, format.maximum), alpha: format.maximum)
        created.fillInks(rich)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for type in [ExportFormat.chroma, .psd, .tiff] {
            let url = directory.appendingPathComponent("plate." + type.fileExtension)
            try DocumentActions.exportDocument(created.document, format: type, options: .init(), to: url)
            let reopened = try app.open(url)
            #expect(reopened.document.inkFormat == format)
            #expect(reopened.document.activeLayer?.inkRaster?.sample(at: .zero) == rich)
            #expect(reopened.document.cmykProfile?.bytes == created.document.cmykProfile?.bytes)
        }
        let rgb = app.createDocument(NewDocumentSpec(size: size, background: .black))
        rgb.convertMode(to: .cmyk, depth: format.depth)
        while rgb.isConvertingMode { await Task.yield() }
        #expect(rgb.document.inkFormat == format)
        rgb.undo()
        #expect(rgb.document.colorMode == .rgb)
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func maskPaintKeepsEveryInk(format: CMYKFormat) async throws {
        let app = AppModel()
        app.foregroundColor = .black
        let session = app.createDocument(.init(size: IntSize(width: 8, height: 3), background: .black, colorMode: .cmyk, bitDepth: format.depth))
        let id = try #require(session.document.activeLayerID)
        session.addMask(id, .revealAll)
        session.paintTarget = .mask
        session.setActiveTool(.pencil)
        let e = ToolEvent(location: CGPoint(x: 2.5,y: 1.5))
        session.activeTool.mouseDown(e, session)
        session.paintTarget = .pixels
        session.activeTool.mouseUp(e, session)
        await session.waitForPendingToolEdits()
        #expect(session.paintTarget == .pixels)
        #expect(session.document.layer(id)?.mask?.value(atDocument: e.pixel) == 0)
        #expect(session.document.layer(id)?.inkRaster?.sample(at: e.pixel) == .black(format))
        session.undo()
        #expect(session.document.layer(id)?.mask?.value(atDocument: e.pixel) == 255)
    }

    /// The Color panel's square and hue strip pick an sRGB color; it becomes the swatch's press separation.
    @Test(arguments: CMYKFormat.allCases)
    func colorPanelPickSeparatesIntoTheSwatchInk(format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        let session = EditorSession(document: Document(size: IntSize(width: 4, height: 4), inkFormat: format, profile: profile),
                                    name: "Picker", app: AppModel())
        let red = RGBA(r: 0.9, g: 0.1, b: 0.1)
        let ink = try #require(session.setInk(separating: red, target: .background))
        #expect(ink == (try profile.separating(red, from: .sRGB, format: format)))
        #expect(session.document.backgroundInk == ink)
        #expect(session.document.foregroundInk == .black(format))
        let preview = try #require(session.inkSwatches?.backgroundRGB)
        #expect(preview.r > 0.6 && preview.g < 0.35 && preview.b < 0.35)
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func mergeDownSharesAnUnmodifiedInkRaster(format: CMYKFormat) throws {
        let defaults = TestDefaults.make("InkMergeShare")
        let app = AppModel(swatchDefaults: defaults)
        var doc = Document(size: IntSize(width: 300, height: 3), inkFormat: format, profile: try .generic())
        let bottom = try #require(doc.activeLayerID)
        let origin = IntPoint(x: -3, y: 1)
        var raster = CMYKRaster(format: format, at: origin)
        let sample = CMYKSample(ink: [1, format.maximum - 1, 17, 59], alpha: format.maximum)
        let p = IntPoint(x: 259, y: 1)
        let hiddenInk = CMYKSample(ink: sample.ink, alpha: 0)
        let outside = IntPoint(x: 300, y: 1)
        raster.edit(.init(x: p.x, y: p.y, width: outside.x - p.x + 1, height: 1)) { coordinate, _ in
            coordinate == p || coordinate == outside ? sample : hiddenInk
        }
        let top = Layer(name: "Plates", content: .inks(raster))
        doc.layers.append(top)
        doc.setActiveLayer(top.id)
        let s = EditorSession(document: doc, name: "Share plates", app: app, viewDefaults: defaults)

        #expect(s.availability.mergeDown == nil)
        s.mergeDown()
        #expect(s.history.current.name == "Merge Down")
        #expect(s.document.layers.map(\.id) == [bottom])
        let merged = try #require(s.document.activeLayer?.inkRaster)
        #expect(merged.sample(at: p) == sample)
        #expect(merged.sample(at: outside) == sample)
        #expect(merged.sample(at: IntPoint(x: p.x + 1, y: p.y)) == hiddenInk)
        #expect(merged.offset == origin && merged.tiles.count == 1)
        let original = try #require(raster.tiles.values.first)
        #expect(merged.tiles.values.first?.storage === original.storage)
        s.undo()
        #expect(s.document.layer(top.id)?.inkRaster?.sample(at: p) == sample)
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == sample)
    }
}

extension NativeCMYKWorkflowTests {
    @Test(arguments: CMYKFormat.allCases)
    func mergeVisibleAndFlattenBakeGroupMasks(format: CMYKFormat) throws {
        let size = IntSize(width: 262, height: 5)
        let maximum = Double(format.maximum)
        let scale: UInt16 = format == .cmyk16 ? 251 : 1
        let back = CMYKSample(ink: SIMD4(193, 7, 113, 61) &* scale, alpha: format.maximum / 3)
        let front = CMYKSample(ink: SIMD4(11, 149, 61, 227) &* scale, alpha: UInt16(Int(format.maximum) * 2 / 3))
        var base = CMYKRaster(format: format, at: IntPoint(x: 3, y: -1))
        base.fill(IntRect(x: -1, y: 0, width: 259, height: 4), with: back)
        let bottom = Layer.group("Lower group", children: [Layer(name: "Base", content: .inks(base))])
        var backing = CMYKRaster(format: format, at: IntPoint(x: -4, y: 2))
        backing.fill(IntRect(x: 253, y: 0, width: 10, height: 4), with: front)
        var upper = Layer(name: "Top", content: .inks(backing))
        upper.opacity = 0.8125
        upper.fillOpacity = 0.6875
        upper.vectorMask = try #require(inkRectMask(x: 255, width: 6))
        var group = Layer.group("Masked", children: [upper])
        group.opacity = 0.9375
        group.fillOpacity = 0.875
        group.mask = LayerMask(size: .zero, fill: 197)
        var hidden = Layer(name: "Hidden", content: .inks(backing))
        hidden.isVisible = false
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        doc.layers = [hidden, bottom, group]
        doc.setActiveLayer(group.id)
        let s = inkSession(doc)
        #expect(s.availability.mergeDown == "The layer below isn't a pixel layer.")
        s.mergeDown()
        #expect(s.document.layers.map(\.id) == [hidden.id, bottom.id, group.id])

        // Source-over on associated process plates with analytically known rectangular mask coverage.
        func expected(_ p: IntPoint, paper: Bool) -> CMYKSample {
            let a = (p.x < 258 && p.y < 4) ? Double(back.alpha) / maximum : 0
            let b = (255..<261).contains(p.x) && p.y < 4
                ? Double(front.alpha) / maximum * 0.8125 * 0.6875 * 0.9375 * 0.875 * 197 / 255 : 0
            let coverage = b + a * (1 - b)
            guard coverage > 0 else { return paper ? .paper(format) : .clear }
            let weight = paper ? 1 : coverage
            let ink = (SIMD4<Double>(front.ink) * b + SIMD4<Double>(back.ink) * a * (1 - b)) / weight
            return CMYKSample(ink: SIMD4<UInt16>(ink.rounded(.toNearestOrAwayFromZero)), alpha: paper ? format.maximum : UInt16((coverage * maximum).rounded()))
        }

        #expect(s.availability.mergeVisible == nil)
        s.mergeVisible()
        #expect(s.document.layers.map(\.id) == [hidden.id, bottom.id])
        #expect(s.document.layer(hidden.id)?.isVisible == false)
        let merged = try #require(s.document.activeLayer?.inkRaster)
        for y in 0..<size.height {
            for x in [0, 253, 254, 255, 256, 257, 258, 260, 261] {
                let p = IntPoint(x: x, y: y)
                let sample = merged.sample(at: p)
                #expect(sample == expected(p, paper: false))
                let before = doc.mergedInks(at: p).quantized(to: format)
                #expect(abs(Int(sample.alpha) - Int(before.alpha)) <= 1)
                for i in 0..<4 { #expect(abs(Int(sample.ink[i]) - Int(before.ink[i])) <= 1) }
            }
        }

        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(s.document, to: url)
        let opened = try DocumentIO.read(from: url)
        let p = IntPoint(x: 256, y: 2)
        #expect(opened.cmykProfile == doc.cmykProfile)
        #expect(opened.layer(bottom.id)?.inkRaster?.sample(at: p) == expected(p, paper: false))
        s.undo()
        #expect(s.document.layers.map(\.id) == doc.layers.map(\.id))
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == merged.sample(at: p))
        s.undo()

        #expect(s.availability.flatten == nil)
        s.flattenImage()
        let background = try #require(s.document.activeLayer)
        #expect(s.document.layers.count == 1 && background.name == "Background" && background.locks == [.position])
        let flattened = try #require(background.inkRaster)
        for p in [p, .zero, IntPoint(x: 260, y: 0), IntPoint(x: 261, y: 4)] {
            #expect(flattened.sample(at: p) == expected(p, paper: true))
        }
        #expect(flattened.sample(at: IntPoint(x: -1, y: 0)) == .clear)
        #expect(s.availability.flatten == "The image is already flat.")
        s.undo()
        #expect(s.document.layers.map(\.id) == doc.layers.map(\.id))
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == expected(p, paper: true))
    }

    private nonisolated static let thinnings = ["opacity", "fill", "mask", "vector mask"]

    /// The only layer with ink in it, over an empty one, still gives up whatever thins it.
    @Test(arguments: CMYKFormat.allCases, thinnings)
    func mergingALoneLayerBakesWhatThinsIt(format: CMYKFormat, thinning: String) throws {
        var doc = Document(size: IntSize(width: 4, height: 2), inkFormat: format, profile: try .generic())
        let bottom = try #require(doc.activeLayerID)
        var raster = CMYKRaster(format: format)
        raster.fill(doc.bounds, with: .black(format))
        var top = Layer(name: "Ink", content: .inks(raster))
        switch thinning {
        case "opacity": top.opacity = 0.6
        case "fill": top.fillOpacity = 0.6
        case "mask": top.mask = LayerMask(size: .zero, fill: 153)
        default: top.vectorMask = try #require(inkRectMask(x: 0, width: 2))
        }
        doc.layers.append(top)
        doc.setActiveLayer(top.id)
        let s = inkSession(doc)
        s.mergeDown()
        let merged = try #require(s.document.layer(bottom))
        #expect(s.document.layers.count == 1 && merged.opacity == 1 && merged.fillOpacity == 1 && merged.mask == nil && merged.vectorMask == nil)
        let thinned = thinning == "vector mask" ? 0 : UInt16((Double(format.maximum) * 0.6).rounded())
        #expect(merged.inkRaster?.sample(at: IntPoint(x: 3, y: 1)).alpha == thinned)
        #expect(merged.inkRaster?.sample(at: .zero).alpha == (thinning == "vector mask" ? format.maximum : thinned))
    }

    @Test(arguments: CMYKFormat.allCases)
    func flatteningALoneLayerPutsPaperUnderItAndStopsAtTheCanvas(format: CMYKFormat) throws {
        var doc = Document(size: IntSize(width: 4, height: 2), inkFormat: format, profile: try .generic())
        let half = CMYKSample(ink: CMYKSample.black(format).ink, alpha: format.maximum / 5 * 2)
        var raster = CMYKRaster(format: format)
        raster.fill(IntRect(x: 0, y: 0, width: 9, height: 1), with: half)
        doc.layers = [Layer(name: "Ink", content: .inks(raster))]
        doc.setActiveLayer(doc.layers[0].id)
        let s = inkSession(doc)
        s.flattenImage()
        let flat = try #require(s.document.activeLayer?.inkRaster)
        #expect(flat.sample(at: .zero) == CMYKSample(ink: CMYKSample.black(format).ink / 5 &* 2, alpha: format.maximum))
        #expect(flat.sample(at: IntPoint(x: 3, y: 1)) == .paper(format))
        for outside in [IntPoint(x: 4, y: 0), IntPoint(x: 8, y: 0), IntPoint(x: 0, y: 2)] { #expect(flat.sample(at: outside) == .clear) }
    }

    @Test(arguments: CMYKFormat.allCases)
    func mergesTakeSiblingsAndKeepNoEmptyTiles(format: CMYKFormat) throws {
        var doc = Document(size: IntSize(width: 4, height: 2), inkFormat: format, profile: try .generic())
        var raster = CMYKRaster(format: format)
        raster.fill(doc.bounds, with: .black(format))
        let inner = Layer(name: "Inner", content: .inks(raster))
        var hidden = Layer(name: "Masked away", content: .inks(raster))
        hidden.mask = LayerMask(size: .zero, fill: 0)
        doc.layers = [Layer.group("Group", children: [inner]), hidden]
        #expect(throws: CMYKDocumentError.self) { try doc.rasterizingInks(only: [inner.id, hidden.id]) }
        #expect(try doc.rasterizingInks(only: [hidden.id]).tiles.isEmpty)
    }

    /// A mask can be smaller than the layer. Outside it the mask's default applies.
    @Test(arguments: CMYKFormat.allCases)
    func applyingASmallMaskReachesTilesBeyondIt(format: CMYKFormat) throws {
        var doc = Document(size: IntSize(width: 600, height: 2), inkFormat: format, profile: try .generic())
        var raster = CMYKRaster(format: format)
        raster.fill(doc.bounds, with: .black(format))
        var layer = Layer(name: "Ink", content: .inks(raster))
        var mask = LayerMask(size: IntSize(width: 2, height: 2), fill: 255)
        mask.defaultValue = 0
        layer.mask = mask
        doc.layers = [layer]
        for lock: LayerLocks in [.pixels, .transparency] {
            var locked = doc
            locked.updateLayer(layer.id) { $0.locks = lock }
            #expect(throws: CMYKDocumentError.self) { try locked.applyInkLayerMask(layer.id) }
        }
        try doc.applyInkLayerMask(layer.id)
        let masked = try #require(doc.layer(layer.id)?.inkRaster)
        #expect(masked.sample(at: .zero) == .black(format))
        for x in [2, 300, 599] { #expect(masked.sample(at: IntPoint(x: x, y: 0)).alpha == 0, "\(x)") }
    }

    @Test(arguments: CMYKFormat.allCases)
    func mergeDownInsideGroupLeavesParentCoverageLive(format: CMYKFormat) throws {
        var doc = Document(size: IntSize(width: 3, height: 2), inkFormat: format, profile: try .generic())
        var raster = CMYKRaster(format: format)
        raster.fill(doc.bounds, with: .black(format))
        let bottom = Layer(name: "Bottom", content: .inks(raster))
        let upper = Layer.group("Upper", children: [Layer(name: "Paper", content: .inks(CMYKRaster(format: format)))])
        var parent = Layer.group("Parent", children: [bottom, upper])
        parent.opacity = 0.375
        parent.mask = LayerMask(size: .zero, fill: 153)
        doc.layers = [parent]
        doc.setActiveLayer(upper.id)
        let s = inkSession(doc)
        #expect(s.availability.mergeDown == nil)
        s.mergeDown()
        #expect(s.document.layers.first?.children?.map(\.id) == [bottom.id])
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == .black(format))
        let expected = UInt16((Double(format.maximum) * 0.375 * 153 / 255).rounded())
        #expect(s.document.mergedInks(at: .zero).quantized(to: format).alpha == expected)
        #expect(s.availability.mergeDown == "There's no layer below to merge into.")
    }

    @Test(arguments: CMYKFormat.allCases, [false, true])
    func applyPixelMaskPreservesPlatesAndVectorMask(format: CMYKFormat, wordMask: Bool) throws {
        let size = IntSize(width: 2, height: 1)
        let alpha = format.maximum - 2
        let raw = CMYKSample(ink: [19, 47, 253, 99], alpha: alpha)
        let hidden = CMYKSample(ink: raw.ink, alpha: 0)
        let p = IntPoint(x: -1, y: 0)
        var raster = CMYKRaster(format: format, at: p)
        raster.edit(IntRect(origin: p, size: size)) { coordinate, _ in coordinate == p ? raw : hidden }
        var layer = Layer(name: "Ink", content: .inks(raster))
        let byte: UInt8 = 53
        let code: UInt16 = wordMask ? 13423 : UInt16(byte) * 257
        var mask = LayerMask(size: size, fill: 0, origin: p)
        if wordMask { mask.setWordBuffer(GrayMask16(size: size, data: [code, .max])) }
        else {
            mask.buffer[0, 0] = byte
            mask.buffer[1, 0] = .max
        }
        layer.mask = mask
        layer.vectorMask = try #require(inkRectMask(x: 0, width: 1))
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        doc.layers = [layer]
        doc.setActiveLayer(layer.id)
        let s = inkSession(doc)
        for lock: LayerLocks in [.pixels, .transparency] {
            s.setLocks(layer.id, lock)
            let count = s.history.entries.count
            let reason = try #require(s.availability.applyMask)
            s.applyMask(layer.id)
            #expect(s.statusMessage == reason && s.history.entries.count == count)
            #expect(s.document.activeLayer?.mask?.code(atDocument: p) == code)
        }
        s.setLocks(layer.id, [])
        #expect(s.availability.applyMask == nil)
        s.applyMask(layer.id)
        let expected = CMYKSample(ink: raw.ink, alpha: UInt16((Double(alpha) * Double(code) / 65535).rounded()))
        #expect(s.document.activeLayer?.mask == nil && s.document.activeLayer?.vectorMask == layer.vectorMask)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == expected)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == hidden)
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == raw)
        #expect(s.document.activeLayer?.mask?.code(atDocument: p) == code)
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == expected)
        #expect(s.availability.applyMask == "The layer has no mask.")
    }

    private func inkSession(_ doc: Document) -> EditorSession {
        let defaults = TestDefaults.make("InkLayerCommands")
        return EditorSession(document: doc, name: "Ink layers", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    private func inkRectMask(x: Int, width: Int) -> VectorMask? {
        let anchors = [(x, -2), (x + width, -2), (x + width, 6), (x, 6)]
            .map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }
        return VectorMask(path: VectorPath(name: "Rectangle", subpaths: [Subpath(anchors: anchors, isClosed: true)]))
    }
}
