import ChromaCore
import ChromaIO
import ChromaRender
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
        let revision = s.structureRevision
        s.cut()
        s.flattenImage()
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
        session.activeTool.mouseDown(ToolEvent(location: .zero), session)
        session.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: -4, y: 2)), session)
        session.newLayer()
        #expect(session.document.layer(id)?.mask?.origin == IntPoint(x: -4,y: 2))
        #expect(session.document.layer(id)?.inkRaster?.offset == IntPoint(x: -4,y: 2))
        session.selectLayer(id)
        session.setLocks(id, [.transparency])
        session.setActiveTool(.eraser)
        let p = ToolEvent(location: CGPoint(x: 18.5, y: 7.5))
        session.activeTool.mouseDown(p, session)
        session.activeTool.mouseUp(p, session)
        #expect(session.document.layer(id)?.inkRaster?.sample(at: p.pixel) == rich)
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
