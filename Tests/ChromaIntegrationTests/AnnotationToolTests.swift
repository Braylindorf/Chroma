import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Color Sampler, Ruler, Slice and Slice Select through the real `EditorSession`: what each gesture leaves in
/// the document and history, commands interleaved mid-gesture, every color mode, geometry operations carrying
/// samplers and slices, the Info panel's readings, Straighten Layer and Export Slices.
@MainActor
@Suite(.serialized) struct AnnotationToolTests {
    @Test(arguments: [false, true])
    func batchExportRefusesLinkedOutputsBeforeWritingAnyFile(artboards: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Output")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let outside = root.appending(path: "Original.chroma")
        var document = Document(size: .init(width: 8, height: 4))
        try DocumentIO.writeNative(document, to: outside)
        let original = try Data(contentsOf: outside)
        let slices = [Slice(rect: IntRect(x: 0, y: 0, width: 4, height: 4), name: "Left"),
                      Slice(rect: IntRect(x: 4, y: 0, width: 4, height: 4), name: "Right")]
        if artboards {
            document.layers = slices.map {
                Layer.artboard($0.name ?? "", Artboard(rect: $0.rect, background: .white), children: [])
            }
        } else {
            document.slices = slices
        }
        let batch: SliceExport.Batch = artboards ? .artboards : .slices
        let format: ExportFormat = artboards ? .png : .tiff
        let targets = batch.targets(document, baseName: "Mock", format: format, in: folder)
        try #require(targets.count == 2)
        try files.createSymbolicLink(at: targets[1], withDestinationURL: outside)
        #expect(throws: IOError.self) { try batch.write(document, baseName: "Mock", format: format, to: folder) }
        #expect(!files.fileExists(atPath: targets[0].path))
        #expect(try files.destinationOfSymbolicLink(atPath: targets[1].path) == outside.path)
        #expect(try Data(contentsOf: outside) == original)
    }

    @Test(arguments: [false, true])
    func batchRefusesDirectoryBeforeReplacingAnEarlierFile(artboards: Bool) throws {
        let folder = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var document = Document(size: IntSize(width: 8, height: 4))
        let slices = [Slice(rect: IntRect(x: 0, y: 0, width: 4, height: 4), name: "Left"),
                      Slice(rect: IntRect(x: 4, y: 0, width: 4, height: 4), name: "Right")]
        let batch: SliceExport.Batch = artboards ? .artboards : .slices
        if artboards {
            document.layers = slices.map { Layer.artboard($0.name ?? "", Artboard(rect: $0.rect)) }
        } else {
            document.slices = slices
        }
        let targets = batch.targets(document, baseName: "Doc", format: .png, in: folder)
        try #require(targets.count == 2)
        let original = Data("previous export".utf8)
        try original.write(to: targets[0])
        try FileManager.default.createDirectory(at: targets[1], withIntermediateDirectories: false)
        #expect(throws: IOError.self) { try batch.write(document, baseName: "Doc", format: .png, to: folder) }
        #expect(try Data(contentsOf: targets[0]) == original)
    }

    @Test(arguments: [ExportFormat.jpeg, .png])
    func oversizedArtboardCannotReplaceAnEarlierFile(_ format: ExportFormat) throws {
        let folder = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let small = Layer.artboard("First", Artboard(rect: IntRect(x: 0, y: 0, width: 1, height: 1)))
        let large = Layer.artboard("Wide", Artboard(rect: IntRect(x: 1, y: 0, width: 100_001, height: 1)))
        var doc = Document(size: IntSize(width: 100_002, height: 1), layers: [large, small])
        let first = folder.appending(path: "Doc-First." + format.fileExtension)
        let original = Data("previous export".utf8)
        try original.write(to: first)
        var options = ExportOptions()
        options.sixteenBit = true
        #expect(throws: (any Error).self) {
            try ArtboardExport.write(doc, baseName: "Doc", format: format, options: options, to: folder)
        }
        #expect(try Data(contentsOf: first) == original)
        // Only the on-canvas part of a board is exported.
        doc.size = IntSize(width: 4, height: 1)
        let urls = try ArtboardExport.write(doc, baseName: "Doc", format: format, options: options, to: folder)
        try #require(urls.count == 2)
        #expect(try DocumentIO.read(from: urls[1]).size == IntSize(width: 3, height: 1))
    }

    // MARK: Fixtures

    static func session(size: IntSize = IntSize(width: 120, height: 90), format: PixelFormat = .rgba8,
                        background: RGBA = .white) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        var doc = Document(size: size, pixelFormat: format, background: background)
        doc.layers.append(Layer.pixels("Paint", format: format))
        doc.setActiveLayer(doc.layers[1].id)
        let s = EditorSession(document: doc, name: "Annotations", app: app)
        s.viewSize = CGSize(width: 800, height: 600)
        // 100%: one document pixel per point, so hit slop is 7 document pixels.
        s.viewport = Viewport(zoom: 1, center: CGPoint(x: Double(size.width) / 2, y: Double(size.height) / 2))
        return s
    }

    static func cmykSession(format: CMYKFormat = .cmyk8) throws -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let doc = Document(size: IntSize(width: 64, height: 48), inkFormat: format, profile: try .generic(), background: .paper(format))
        let s = EditorSession(document: doc, name: "Plates", app: app)
        s.viewSize = CGSize(width: 800, height: 600)
        s.viewport = Viewport(zoom: 1, center: CGPoint(x: 32, y: 24))
        return s
    }

    func event(_ s: EditorSession, _ p: CGPoint, _ mods: ToolModifiers = [], clicks: Int = 1) -> ToolEvent {
        ToolEvent(location: p, viewLocation: s.viewport.documentToView(p, viewSize: s.viewSize), modifiers: mods,
                  clickCount: clicks, timestamp: 0)
    }

    func click(_ s: EditorSession, _ p: CGPoint, _ mods: ToolModifiers = [], clicks: Int = 1) {
        let tool = s.activeTool
        tool.mouseDown(event(s, p, mods, clicks: clicks), s)
        tool.mouseUp(event(s, p, mods, clicks: clicks), s)
    }

    /// Down at `a`, drags in `steps` to `b`, runs `mid` halfway, then releases at `b`.
    func drag(_ s: EditorSession, _ a: CGPoint, _ b: CGPoint, _ mods: ToolModifiers = [], steps: Int = 4,
              mid: () -> Void = {}) {
        let tool = s.activeTool
        tool.mouseDown(event(s, a, mods), s)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            tool.mouseDragged(event(s, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), mods), s)
            if i == steps / 2 { mid() }
        }
        tool.mouseUp(event(s, b, mods), s)
    }

    func expectSettled(_ s: EditorSession, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!s.activeTool.hasPendingState, sourceLocation: sourceLocation)
        #expect(s.document.colorSamplers == s.committedDocument.colorSamplers, sourceLocation: sourceLocation)
        #expect(s.document.slices == s.committedDocument.slices, sourceLocation: sourceLocation)
    }

    // MARK: Color Sampler

    @Test func samplerClickPlacesOnPixelCenterAsOneStep() {
        let s = Self.session()
        s.setActiveTool(.colorSampler)
        let steps = s.history.entries.count
        click(s, CGPoint(x: 20.3, y: 30.7))
        #expect(s.document.colorSamplers.map(\.location) == [CGPoint(x: 20.5, y: 30.5)])
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Color Sampler")
        expectSettled(s)
        s.undo()
        #expect(s.document.colorSamplers.isEmpty)
        s.redo()
        #expect(s.document.colorSamplers.count == 1)
        // A click off the canvas places nothing.
        click(s, CGPoint(x: -5, y: 10))
        #expect(s.document.colorSamplers.count == 1)
    }

    @Test func samplerLimitIsTen() {
        let s = Self.session()
        s.setActiveTool(.colorSampler)
        for i in 0..<10 { click(s, CGPoint(x: 5 + Double(i) * 11, y: 10)) }
        #expect(s.document.colorSamplers.count == 10)
        let steps = s.history.entries.count
        let revision = s.statusMessageRevision
        click(s, CGPoint(x: 50, y: 60))
        #expect(s.document.colorSamplers.count == 10)
        #expect(s.history.entries.count == steps)
        #expect(s.statusMessageRevision > revision)
        #expect(s.statusMessage?.contains("10 color samplers") == true)
        expectSettled(s)
    }

    @Test func samplerDragMovesOptionClickDeletesAndOffCanvasDeletes() {
        let s = Self.session()
        s.setActiveTool(.colorSampler)
        for x in [10.0, 40, 70] { click(s, CGPoint(x: x, y: 20)) }
        let ids = s.document.colorSamplers.map(\.id)
        // Grab #2 a few pixels off its center (inside the hit slop) and move it.
        drag(s, CGPoint(x: 43, y: 22), CGPoint(x: 60, y: 70))
        #expect(s.document.colorSamplers.map(\.id) == ids, "moving keeps the numbering")
        #expect(s.document.colorSamplers[1].location == CGPoint(x: 60.5, y: 70.5))
        #expect(s.history.current.name == "Move Color Sampler")
        // Option-click #1: #2 and #3 become #1 and #2.
        click(s, CGPoint(x: 10, y: 20), [.option])
        #expect(s.document.colorSamplers.map(\.id) == [ids[1], ids[2]])
        #expect(s.history.current.name == "Delete Color Sampler")
        // Option-click on nothing does nothing.
        let steps = s.history.entries.count
        click(s, CGPoint(x: 100, y: 80), [.option])
        #expect(s.history.entries.count == steps)
        // Dragging a sampler off the canvas deletes it.
        drag(s, CGPoint(x: 70.5, y: 20.5), CGPoint(x: -20, y: 20))
        #expect(s.document.colorSamplers.map(\.id) == [ids[1]])
        #expect(s.history.current.name == "Delete Color Sampler")
        expectSettled(s)
        s.undo()
        #expect(s.document.colorSamplers.map(\.id) == [ids[1], ids[2]])
    }

    @Test func samplerEscapeUndoAndLayerDeleteMidDrag() {
        let s = Self.session()
        s.setActiveTool(.colorSampler)
        click(s, CGPoint(x: 30, y: 30))
        let placed = s.document.colorSamplers[0]
        let steps = s.history.entries.count
        let tool = s.activeTool

        // Escape mid-drag puts it back.
        tool.mouseDown(event(s, CGPoint(x: 30, y: 30)), s)
        tool.mouseDragged(event(s, CGPoint(x: 60, y: 60)), s)
        #expect(tool.hasPendingState)
        #expect(s.document.colorSamplers[0].location == CGPoint(x: 60.5, y: 60.5), "the canvas shows it moving")
        #expect(tool.keyDown(.escape, modifiers: [], s))
        tool.mouseUp(event(s, CGPoint(x: 60, y: 60)), s)
        #expect(s.document.colorSamplers == [placed])
        #expect(s.history.entries.count == steps)
        expectSettled(s)

        // Undo mid-drag cancels the drag and stops there: the placed sampler stays.
        tool.mouseDown(event(s, CGPoint(x: 30, y: 30)), s)
        tool.mouseDragged(event(s, CGPoint(x: 50, y: 50)), s)
        s.undo()
        tool.mouseDragged(event(s, CGPoint(x: 55, y: 55)), s)
        tool.mouseUp(event(s, CGPoint(x: 55, y: 55)), s)
        #expect(s.document.colorSamplers == [placed])
        #expect(s.history.entries.count == steps)
        expectSettled(s)

        // Deleting a layer mid-placement commits the sampler first, as its own step.
        let layer = s.document.activeLayerID
        drag(s, CGPoint(x: 80, y: 20), CGPoint(x: 90, y: 25)) { s.deleteSelectedLayers() }
        #expect(s.document.colorSamplers.count == 2)
        #expect(layer.flatMap { s.document.layer($0) } == nil)
        expectSettled(s)
        s.undo()
        #expect(layer.flatMap { s.document.layer($0) } != nil, "undo restores the layer first")
        #expect(s.document.colorSamplers.count == 2)
        s.undo()
        #expect(s.document.colorSamplers == [placed])
    }

    // MARK: Readings

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func rgbReadingsAtEveryDepth(_ format: PixelFormat) {
        var doc = Document(size: IntSize(width: 16, height: 16), pixelFormat: format, background: RGBA(r: 1, g: 0.5, b: 0, a: 1))
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 4.5, y: 4.5))]
        let reading = SamplerReading.read(doc, samplers: doc.colorSamplers, size: 1)[doc.colorSamplers[0].id]
        let values = reading?.channels.map(\.value)
        if format == .rgba32f {
            #expect(values == ["1.0000", "0.5000", "0.0000"])
        } else {
            #expect(values == ["255", "128", "0"])
        }
        #expect(reading?.channels.map(\.label) == ["R", "G", "B"])
        #expect(reading?.opacity == 1)
    }

    @Test func readingsAverageTheSampleSizeSquare() {
        var doc = Document(size: IntSize(width: 40, height: 10), background: .white)
        let id = doc.layers[0].id
        doc.updateLayer(id) { layer in
            layer.withPixels { $0.surface.fill(premultiplied: RGBA.black.premultiplied, in: IntRect(x: 0, y: 0, width: 20, height: 10)) }
        }
        // Pixel 19 is the last black column: a 3×3 square covers two black columns and one white.
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 19.5, y: 5.5))]
        let s = doc.colorSamplers[0].id
        #expect(SamplerReading.read(doc, samplers: doc.colorSamplers, size: 1)[s]?.channels.map(\.value) == ["0", "0", "0"])
        #expect(SamplerReading.read(doc, samplers: doc.colorSamplers, size: 3)[s]?.channels.map(\.value) == ["85", "85", "85"])
    }

    @Test func grayLabAndBitmapReadingsUseTheModesChannels() {
        var gray = Document(size: IntSize(width: 8, height: 8), background: RGBA(r: 0.25, g: 0.25, b: 0.25, a: 1))
        gray.convertColorMode(to: .grayscale, depth: .eight)
        gray.colorSamplers = [ColorSampler(at: CGPoint(x: 2.5, y: 2.5))]
        let g = SamplerReading.read(gray, samplers: gray.colorSamplers, size: 1)[gray.colorSamplers[0].id]
        #expect(g?.channels.map(\.label) == ["K"])
        #expect(g?.channels.first?.value == "75%")

        var bitmap = Document(size: IntSize(width: 8, height: 8), background: .black)
        bitmap.convertColorMode(to: .bitmap, depth: .one)
        bitmap.colorSamplers = [ColorSampler(at: CGPoint(x: 2.5, y: 2.5))]
        #expect(SamplerReading.read(bitmap, samplers: bitmap.colorSamplers, size: 1)[bitmap.colorSamplers[0].id]?
            .channels.map(\.value) == ["100%"])

        var lab = Document(size: IntSize(width: 8, height: 8), background: .white)
        lab.convertColorMode(to: .lab, depth: .sixteen)
        lab.colorSamplers = [ColorSampler(at: CGPoint(x: 2.5, y: 2.5))]
        let l = SamplerReading.read(lab, samplers: lab.colorSamplers, size: 1)[lab.colorSamplers[0].id]
        #expect(l?.channels.map(\.label) == ["L", "a", "b"])
        #expect(l?.channels.map(\.value) == ["100", "0", "0"])
    }

    @Test(arguments: CMYKFormat.allCases)
    func cmykReadingsAreRealMergedInks(_ format: CMYKFormat) throws {
        let s = try Self.cmykSession(format: format)
        let id = try #require(s.document.activeLayerID)
        let half = UInt16((Int(format.maximum) + 1) / 2)
        let ink = CMYKSample(ink: SIMD4(half, 0, format.maximum, 0), alpha: format.maximum)
        s.perform("Plate") { doc in
            let bounds = doc.bounds
            doc.updateLayer(id) { $0.withInks { $0.edit(bounds) { _, _ in ink } } }
        }
        #expect(ToolID.colorSampler.unavailableReason(mode: .cmyk, depth: s.document.bitDepth) == nil)
        s.setActiveTool(.colorSampler)
        #expect(s.app.activeToolID == .colorSampler)
        click(s, CGPoint(x: 10, y: 10))
        #expect(s.document.colorSamplers.count == 1)
        #expect(s.history.current.name == "Color Sampler")
        let reading = SamplerReading.read(s.document, samplers: s.document.colorSamplers, size: 3)[s.document.colorSamplers[0].id]
        #expect(reading?.channels.map(\.label) == ["C", "M", "Y", "K"])
        #expect(reading?.channels.map(\.value) == ["50%", "0%", "100%", "0%"])
    }

    @Test func readingsModelFollowsEditsAndDropsStaleResults() async {
        let s = Self.session(background: RGBA(r: 1, g: 0, b: 0, a: 1))
        s.setActiveTool(.colorSampler)
        click(s, CGPoint(x: 10, y: 10))
        let id = s.document.colorSamplers[0].id
        let readings = ColorSamplerReadings.for(s)
        #expect(ColorSamplerReadings.for(s) === readings, "one model per session")
        readings.refresh(s)
        await readings.settle()
        #expect(readings.readings[id]?.channels.map(\.value) == ["255", "0", "0"])

        // Paint the paint layer blue; a refresh that a newer one replaces never publishes.
        let layer = s.document.layers[1].id
        s.perform("Fill") { doc in
            doc.updateLayer(layer) { $0.withPixels { $0.surface.fill(premultiplied: RGBA(r: 0, g: 0, b: 1, a: 1).premultiplied, in: IntRect(x: 0, y: 0, width: 30, height: 30)) } }
        }
        readings.refresh(s)
        s.perform("Fill") { doc in
            doc.updateLayer(layer) { $0.withPixels { $0.surface.fill(premultiplied: RGBA(r: 0, g: 1, b: 0, a: 1).premultiplied, in: IntRect(x: 0, y: 0, width: 30, height: 30)) } }
        }
        readings.refresh(s)
        await readings.settle()
        #expect(readings.readings[id]?.channels.map(\.value) == ["0", "255", "0"])
    }

    // MARK: Geometry carries samplers and slices

    static func annotated() -> EditorSession {
        let s = session(size: IntSize(width: 100, height: 80))
        s.perform("Annotate") { d in
            d.colorSamplers = [ColorSampler(at: CGPoint(x: 10.5, y: 20.5)), ColorSampler(at: CGPoint(x: 95.5, y: 5.5))]
            d.slices = [Slice(rect: IntRect(x: 10, y: 10, width: 30, height: 20), name: "Hero")]
        }
        return s
    }

    @Test func cropCanvasSizeImageSizeRotateAndFlipMapAnnotations() {
        func check(_ name: String, _ op: (EditorSession) -> Void, samplers: [CGPoint], slice: IntRect?) {
            let s = Self.annotated()
            let before = s.document.colorSamplers
            op(s)
            #expect(s.document.colorSamplers.map(\.location) == samplers, "\(name)")
            #expect(s.document.slices.first?.rect == slice, "\(name)")
            if slice != nil { #expect(s.document.slices.first?.name == "Hero", "\(name)") }
            s.undo()
            #expect(s.document.colorSamplers == before, "\(name) undo")
        }
        check("crop", { $0.transformDocument("Crop") { ImageOps.crop($0, to: IntRect(x: 5, y: 5, width: 50, height: 50)) } },
              samplers: [CGPoint(x: 5.5, y: 15.5)], slice: IntRect(x: 5, y: 5, width: 30, height: 20))
        check("canvas size", { $0.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: IntSize(width: 120, height: 100), anchor: .center, fill: nil) } },
              samplers: [CGPoint(x: 20.5, y: 30.5), CGPoint(x: 105.5, y: 15.5)], slice: IntRect(x: 20, y: 20, width: 30, height: 20))
        check("image size", { $0.transformDocument("Image Size") { ImageOps.resizeImage($0, to: IntSize(width: 200, height: 160), interpolation: .bicubic) } },
              samplers: [CGPoint(x: 21.5, y: 41.5), CGPoint(x: 191.5, y: 11.5)], slice: IntRect(x: 20, y: 20, width: 60, height: 40))
        check("rotate", { $0.rotateCanvas(.clockwise90) },
              samplers: [CGPoint(x: 59.5, y: 10.5), CGPoint(x: 74.5, y: 95.5)], slice: IntRect(x: 50, y: 10, width: 20, height: 30))
        check("flip", { $0.flipCanvas(horizontal: true) },
              samplers: [CGPoint(x: 89.5, y: 20.5), CGPoint(x: 4.5, y: 5.5)], slice: IntRect(x: 60, y: 10, width: 30, height: 20))
        check("crop away", { $0.transformDocument("Crop") { ImageOps.crop($0, to: IntRect(x: 60, y: 40, width: 30, height: 30)) } },
              samplers: [], slice: nil)
    }

    // MARK: Every mode and depth

    @Test func annotationToolsWorkInEveryModeAndDepth() throws {
        let cases: [(ColorMode, BitDepth)] = [(.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight),
                                              (.grayscale, .sixteen), (.bitmap, .one), (.lab, .eight), (.lab, .sixteen)]
        for (mode, depth) in cases {
            let s = Self.session()
            s.perform("Mode") { $0.convertColorMode(to: mode, depth: depth) }
            for tool in [ToolID.colorSampler, .ruler, .slice, .sliceSelect] {
                #expect(tool.unavailableReason(mode: mode, depth: depth) == nil, "\(tool) \(mode) \(depth)")
            }
            s.setActiveTool(.colorSampler)
            click(s, CGPoint(x: 20, y: 20))
            s.setActiveTool(.slice)
            drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 40))
            s.setActiveTool(.ruler)
            drag(s, CGPoint(x: 10, y: 60), CGPoint(x: 80, y: 60))
            #expect(s.document.colorSamplers.count == 1, "\(mode) \(depth)")
            #expect(s.document.slices.map(\.rect) == [IntRect(x: 10, y: 10, width: 40, height: 30)], "\(mode) \(depth)")
            #expect(s.rulerTool?.line?.length == 70, "\(mode) \(depth)")
            #expect(s.document.colorMode == mode && s.document.bitDepth == depth)
        }
        let c = try Self.cmykSession()
        for tool in [ToolID.colorSampler, .ruler, .slice, .sliceSelect] {
            c.setActiveTool(tool)
            #expect(c.app.activeToolID == tool, "\(tool) in CMYK")
        }
        c.setActiveTool(.slice)
        drag(c, CGPoint(x: 4, y: 4), CGPoint(x: 30, y: 20))
        #expect(c.document.slices.count == 1)
        #expect(c.history.current.name == "Slice Tool")
    }

    // MARK: Ruler

    @Test func rulerMeasuresWithoutHistoryOrPendingState() throws {
        let s = Self.session()
        s.setActiveTool(.ruler)
        let ruler = try #require(s.rulerTool)
        let steps = s.history.entries.count
        drag(s, CGPoint(x: 10, y: 50), CGPoint(x: 60, y: 40)) {
            #expect(!s.activeTool.hasPendingState, "a ruler drag is not pending state")
        }
        let line = try #require(ruler.line)
        #expect(line.start == CGPoint(x: 10, y: 50) && line.end == CGPoint(x: 60, y: 40))
        #expect(abs(line.angle - 11.3099) < 0.001)
        #expect(abs(line.length - 50.990) < 0.001)
        #expect(ruler.readout.measurement == line, "the readout has the final line")
        #expect(s.history.entries.count == steps)
        #expect(s.activeTool.overlay(s).contains { if case .line = $0 { true } else { false } })
        // The line belongs to the Ruler: other tools don't show it, and it is still there on return.
        s.setActiveTool(.brush)
        s.setActiveTool(.ruler)
        #expect(ruler.line == line)

        // Dragging an end adjusts it; dragging the body moves the line.
        drag(s, CGPoint(x: 60, y: 40), CGPoint(x: 60, y: 70))
        #expect(ruler.line == RulerMeasurement(start: CGPoint(x: 10, y: 50), end: CGPoint(x: 60, y: 70)))
        drag(s, CGPoint(x: 35, y: 60), CGPoint(x: 45, y: 60))
        #expect(ruler.line == RulerMeasurement(start: CGPoint(x: 20, y: 50), end: CGPoint(x: 70, y: 70)))

        // Escape mid-drag restores the previous line.
        let tool = s.activeTool
        tool.mouseDown(event(s, CGPoint(x: 100, y: 10)), s)
        tool.mouseDragged(event(s, CGPoint(x: 110, y: 80)), s)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        tool.mouseUp(event(s, CGPoint(x: 110, y: 80)), s)
        #expect(ruler.line == RulerMeasurement(start: CGPoint(x: 20, y: 50), end: CGPoint(x: 70, y: 70)))

        // A click without a drag clears it, as does Clear.
        click(s, CGPoint(x: 100, y: 10))
        #expect(ruler.line == nil && ruler.readout.measurement == nil)
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 10))
        s.clearRuler()
        #expect(ruler.line == nil && ruler.readout.measurement == nil)
        #expect(s.history.entries.count == steps)
    }

    @Test func rulerShiftConstrainsTo45Degrees() throws {
        let s = Self.session()
        s.setActiveTool(.ruler)
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 14), [.shift])
        let flat = try #require(s.rulerTool?.line)
        #expect(flat.end.y == 10 && abs(flat.end.x - 50) < 0.5)
        drag(s, CGPoint(x: 100, y: 10), CGPoint(x: 70, y: 38), [.shift])
        let diagonal = try #require(s.rulerTool?.line)
        #expect(abs(abs(diagonal.angle) - 135) < 1e-9 || abs(abs(diagonal.angle) - 45) < 1e-9, "\(diagonal.angle)")
    }

    @Test func straightenLayerLevelsTheRulerAsOneStep() throws {
        let s = Self.session(size: IntSize(width: 200, height: 200))
        let layer = s.document.layers[1].id
        let red = RGBA(r: 1, g: 0, b: 0, a: 1)
        s.perform("Bar") { doc in
            doc.updateLayer(layer) { $0.withPixels { $0.surface.fill(premultiplied: red.premultiplied, in: IntRect(x: 40, y: 98, width: 120, height: 5)) } }
        }
        s.setActiveTool(.ruler)
        // A line rising 10° to the right.
        let angle = 10.0 * .pi / 180
        drag(s, CGPoint(x: 50, y: 150), CGPoint(x: 50 + 100 * cos(angle), y: 150 - 100 * sin(angle)))
        #expect(abs((s.rulerTool?.line?.straighteningRotation ?? 0) - 10) < 1e-6)
        #expect(s.straightenLayerUnavailableReason == nil)
        let steps = s.history.entries.count
        s.straightenActiveLayer()
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Straighten Layer")
        #expect(s.rulerTool?.line == nil, "straightening clears the ruler")
        // The bar turned 10° clockwise about its center (100, 100.5).
        let raster = try #require(s.document.layer(layer)?.raster)
        func alpha(_ x: Int, _ y: Int) -> Float { raster.pixel(atDocument: IntPoint(x: x, y: y)).w }
        #expect(alpha(100, 100) > 0.9)
        #expect(alpha(150, 100) < 0.1, "the bar left its old place")
        let p = CGPoint(x: 100 + 50 * cos(angle), y: 100.5 + 50 * sin(angle))
        #expect(alpha(Int(p.x), Int(p.y)) > 0.9, "the bar is where a 10° clockwise turn puts it")
        s.undo()
        #expect(s.document.layer(layer)?.raster?.pixel(atDocument: IntPoint(x: 150, y: 100)).w ?? 0 > 0.9)
    }

    @Test(arguments: [70, 70_000]) func straightenCommitsOnlyIfTheMaskCanTurn(width: Int) throws {
        let s = Self.session()
        let id = try #require(s.document.activeLayerID)
        let size = IntSize(width: width, height: 1)
        s.perform("Mask") { doc in
            doc.updateLayer(id) { layer in
                layer.mask = LayerMask(size: size)
                layer.withPixels { $0.write(PixelBuffer(width: 4, height: 4, fill: RGBA.black), atDocument: .zero) }
            }
        }
        s.markSavedAtCurrentState()
        s.newLayer()
        s.undo()
        try #require(s.history.canRedo && !s.isDirty)
        s.setActiveTool(.ruler)
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 40))
        s.straightenActiveLayer()
        if width == 70 {
            #expect(s.document.layer(id)?.mask?.size != size)
            #expect(s.rulerTool?.line == nil)
            #expect(s.history.current.name == "Straighten Layer")
            s.undo()
        } else {
            #expect(s.statusMessage?.contains("mask dimensions") == true)
            #expect(s.rulerTool?.line != nil)
            #expect(s.history.canRedo)
        }
        #expect(!s.isDirty)
        #expect(s.document.layer(id)?.mask?.size == size)
        #expect(s.document.layer(id)?.raster?.pixel(atDocument: .zero).w == 1)
    }

    @Test func openingAndStraighteningADeepGroupFindsTheLockedChild() throws {
        let image = PixelBuffer(width: 80, height: 50, fill: .white)
        var layer = Layer.pixels("Locked ink", buffer: image, format: .rgba8)
        layer.locks.insert(.position)
        for _ in 0..<25 { layer = .group("Group", children: [layer]) }
        let s = EditorSession(document: Document(size: image.size, layers: [layer]), name: "Nested", app: AppModel())
        try #require(s.document.activeLayerID == layer.id)
        s.setActiveTool(.ruler)
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 40))
        s.straightenActiveLayer()
        #expect(s.statusMessage?.contains("Locked ink") == true)
        #expect(s.rulerTool?.line != nil)
        #expect(!s.isDirty)
    }

    @Test func straightenLayerIsRefusedWhereRotationIs() throws {
        let s = Self.session()
        s.setActiveTool(.ruler)
        #expect(s.straightenLayerUnavailableReason != nil, "no line yet")
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 10))
        #expect(s.straightenLayerUnavailableReason == "The measured line is already level.")
        drag(s, CGPoint(x: 10, y: 40), CGPoint(x: 60, y: 30))
        let steps = s.history.entries.count
        let id = try #require(s.document.activeLayerID)
        s.setLocks(id, [.position])
        let afterLock = s.history.entries.count
        s.straightenActiveLayer()
        #expect(s.history.entries.count == afterLock)
        #expect(s.statusMessage?.contains("locked") == true)
        #expect(s.rulerTool?.line != nil, "a refused straighten keeps the line")
        #expect(afterLock >= steps)

        let c = try Self.cmykSession()
        c.setActiveTool(.ruler)
        drag(c, CGPoint(x: 4, y: 30), CGPoint(x: 40, y: 20))
        #expect(c.straightenLayerUnavailableReason?.contains("CMYK") == true)
        let cmykSteps = c.history.entries.count
        c.straightenActiveLayer()
        #expect(c.history.entries.count == cmykSteps)
    }

    /// A linked pattern turns with its layer. An unlinked one has nothing to turn without a mask.
    @Test(arguments: [true, false]) func straightenTurnsALinkedPattern(linked: Bool) throws {
        let s = Self.session()
        let fill = PatternFill(pattern: Pattern.builtInPresets[0], linkWithLayer: linked)
        let id = try #require(s.document.activeLayerID)
        s.perform("Pattern") { $0.updateLayer(id) { $0.content = .patternFill(fill) } }
        s.setActiveTool(.ruler)
        drag(s, CGPoint(x: 10, y: 40), CGPoint(x: 60, y: 30))
        let steps = s.history.entries.count
        s.straightenActiveLayer()
        #expect(s.history.entries.count == steps + (linked ? 1 : 0))
        guard case .patternFill(let turned)? = s.document.layer(id)?.content else { Issue.record("Expected a live pattern"); return }
        #expect((turned != fill) == linked)
        if !linked { #expect(s.statusMessage?.contains("has no pixels to rotate") == true) }
    }

    // MARK: Slice

    @Test func sliceDragAddsOneSliceAndSelectsIt() throws {
        let s = Self.session()
        s.setActiveTool(.slice)
        let steps = s.history.entries.count
        drag(s, CGPoint(x: 10.4, y: 10.2), CGPoint(x: 50, y: 40)) {
            #expect(s.activeTool.hasPendingState)
            #expect(s.document.slices.count == 1, "the canvas shows the slice while it is drawn")
        }
        let slice = try #require(s.document.slices.first)
        #expect(slice.rect == IntRect(x: 10, y: 10, width: 40, height: 30))
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Slice Tool")
        #expect(s.sliceSelectTool?.selection.selectedID == slice.id)
        expectSettled(s)
        // A click without a drag adds nothing; slices are clipped to the canvas.
        click(s, CGPoint(x: 70, y: 70))
        #expect(s.document.slices.count == 1)
        drag(s, CGPoint(x: 100, y: 80), CGPoint(x: 140, y: 120))
        #expect(s.document.slices.last?.rect == IntRect(x: 100, y: 80, width: 20, height: 10))
        // Entirely off the canvas: nothing.
        let count = s.history.entries.count
        drag(s, CGPoint(x: -40, y: -40), CGPoint(x: -10, y: -10))
        #expect(s.history.entries.count == count)
    }

    @Test func sliceStylesAndModifiers() {
        let s = Self.session()
        s.setActiveTool(.slice)
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 30), [.shift])
        #expect(s.document.slices.last?.rect == IntRect(x: 10, y: 10, width: 40, height: 40), "Shift: square")
        drag(s, CGPoint(x: 60, y: 50), CGPoint(x: 70, y: 55), [.option])
        #expect(s.document.slices.last?.rect == IntRect(x: 50, y: 45, width: 20, height: 10), "Option: from the center")
        s.options.annotation.sliceStyle = .fixedRatio
        s.options.annotation.sliceWidth = 2
        s.options.annotation.sliceHeight = 1
        drag(s, CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 40))
        #expect(s.document.slices.last?.rect == IntRect(x: 0, y: 0, width: 80, height: 40), "2:1, the taller extent decides")
        s.options.annotation.sliceStyle = .fixedSize
        s.options.annotation.sliceFixedWidth = 30
        s.options.annotation.sliceFixedHeight = 20
        let steps = s.history.entries.count
        click(s, CGPoint(x: 5, y: 60))
        #expect(s.document.slices.last?.rect == IntRect(x: 5, y: 60, width: 30, height: 20), "Fixed Size: a click places it")
        #expect(s.history.entries.count == steps + 1)
        drag(s, CGPoint(x: 5, y: 5), CGPoint(x: 15, y: 25))
        #expect(s.document.slices.last?.rect == IntRect(x: 15, y: 25, width: 30, height: 20), "dragging moves a fixed-size slice")
    }

    @Test func sliceEscapeUndoAndCommandsMidDrag() {
        let s = Self.session()
        s.setActiveTool(.slice)
        let steps = s.history.entries.count
        let tool = s.activeTool
        tool.mouseDown(event(s, CGPoint(x: 10, y: 10)), s)
        tool.mouseDragged(event(s, CGPoint(x: 40, y: 40)), s)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        tool.mouseUp(event(s, CGPoint(x: 40, y: 40)), s)
        #expect(s.document.slices.isEmpty)
        #expect(s.history.entries.count == steps)
        // Undo mid-drag cancels the new slice only.
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 40)) { s.undo() }
        #expect(s.document.slices.isEmpty)
        #expect(s.history.entries.count == steps)
        expectSettled(s)
        // A canvas resize mid-drag commits the slice first and then moves it with the canvas.
        drag(s, CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 40)) {
            s.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: IntSize(width: 140, height: 110), anchor: .bottomRight, fill: nil) }
        }
        #expect(s.document.slices.map(\.rect) == [IntRect(x: 30, y: 30, width: 15, height: 15)])
        #expect(s.history.entries.count == steps + 2)
        expectSettled(s)
    }

    @Test func sliceNumberingAndStacking() {
        var doc = Document(size: IntSize(width: 100, height: 100))
        let a = Slice(rect: IntRect(x: 10, y: 10, width: 40, height: 30))
        let b = Slice(rect: IntRect(x: 30, y: 20, width: 40, height: 30))
        let c = Slice(rect: IntRect(x: 0, y: 10, width: 5, height: 5))
        doc.slices = [a, b, c]
        #expect(doc.slice(at: CGPoint(x: 35, y: 25))?.id == b.id, "the later slice is on top")
        #expect(doc.slice(at: CGPoint(x: 12, y: 12))?.id == a.id)
        let numbers = Slice.numbers(doc.slices)
        #expect(numbers[c.id] == 1 && numbers[a.id] == 2 && numbers[b.id] == 3, "top to bottom, then left to right")
        #expect(Slice.ordered(doc.slices).map(\.id) == [c.id, a.id, b.id])
        // Identical slices still get distinct numbers.
        let twin = Slice(rect: a.rect)
        #expect(Set(Slice.numbers(doc.slices + [twin]).values).count == 4)
    }

    // MARK: Slice Select

    static func sliced() -> EditorSession {
        let s = session()
        s.perform("Slices") { d in
            d.slices = [Slice(rect: IntRect(x: 10, y: 10, width: 40, height: 30)), Slice(rect: IntRect(x: 60, y: 40, width: 30, height: 30))]
        }
        s.setActiveTool(.sliceSelect)
        return s
    }

    @Test func sliceSelectSelectsMovesResizesAndDeletes() throws {
        let s = Self.sliced()
        let first = s.document.slices[0].id, second = s.document.slices[1].id
        let selection = try #require(s.sliceSelectTool?.selection)
        let steps = s.history.entries.count
        click(s, CGPoint(x: 20, y: 20))
        #expect(selection.selectedID == first)
        #expect(s.history.entries.count == steps, "selecting is not a history step")
        #expect(s.activeTool.overlay(s).contains { if case .handles(let p) = $0 { p.count == 8 } else { false } })

        drag(s, CGPoint(x: 20, y: 20), CGPoint(x: 25, y: 26))
        #expect(s.document.slices[0].rect == IntRect(x: 15, y: 16, width: 40, height: 30))
        #expect(s.history.current.name == "Move Slice")
        // Moves stop at the canvas edge; Shift keeps one axis. (The press is away from the handles, which a press
        // within 7 points grabs first.)
        drag(s, CGPoint(x: 35, y: 30), CGPoint(x: -100, y: 34), [.shift])
        #expect(s.document.slices[0].rect == IntRect(x: 0, y: 16, width: 40, height: 30))
        // The bottom-right handle resizes.
        drag(s, CGPoint(x: 40, y: 46), CGPoint(x: 52, y: 50))
        #expect(s.document.slices[0].rect == IntRect(x: 0, y: 16, width: 52, height: 34))
        #expect(s.history.current.name == "Resize Slice")
        // Arrows nudge (Shift: 10 px), one step each.
        let before = s.history.entries.count
        #expect(s.activeTool.keyDown(.right, modifiers: [.shift], s))
        #expect(s.document.slices[0].rect.x == 10)
        #expect(s.history.entries.count == before + 1)
        // Delete removes the selected slice.
        #expect(s.activeTool.keyDown(.delete, modifiers: [], s))
        #expect(s.document.slices.map(\.id) == [second])
        #expect(s.history.current.name == "Delete Slice")
        #expect(selection.selectedID == nil)
        // A click on nothing deselects.
        click(s, CGPoint(x: 70, y: 50))
        #expect(selection.selectedID == second)
        click(s, CGPoint(x: 5, y: 85))
        #expect(selection.selectedID == nil)
        expectSettled(s)
        s.undo()
        #expect(s.document.slices.count == 2)
    }

    @Test func sliceSelectDoubleClickNameAndBoundsCommands() throws {
        let s = Self.sliced()
        let selection = try #require(s.sliceSelectTool?.selection)
        let id = s.document.slices[1].id
        let requests = selection.nameEditRequest
        let steps = s.history.entries.count
        click(s, CGPoint(x: 70, y: 50))
        click(s, CGPoint(x: 70, y: 50), clicks: 2)
        #expect(selection.nameEditRequest == requests + 1)
        #expect(!s.activeTool.hasPendingState)
        #expect(s.history.entries.count == steps)
        #expect(s.selectedSlice?.id == id)
        s.renameSlice(id, to: "  Button  ")
        #expect(s.document.slices[1].name == "Button")
        #expect(s.history.current.name == "Slice Options")
        s.renameSlice(id, to: "Button")
        #expect(s.history.entries.count == steps + 1, "an unchanged name is not a step")
        s.renameSlice(id, to: "")
        #expect(s.document.slices[1].name == nil)
        s.setSliceRect(id, IntRect(x: 100, y: 80, width: 50, height: 50))
        #expect(s.document.slices[1].rect == IntRect(x: 100, y: 80, width: 20, height: 10), "clipped to the canvas")
        s.deleteSlice(id)
        #expect(s.document.slices.count == 1)
        #expect(selection.selectedID == nil)
    }

    @Test func sliceSelectUndoAndLayerDeleteMidMove() {
        let s = Self.sliced()
        let original = s.document.slices
        let steps = s.history.entries.count
        drag(s, CGPoint(x: 20, y: 20), CGPoint(x: 30, y: 30)) { s.undo() }
        #expect(s.document.slices == original)
        #expect(s.history.entries.count == steps)
        expectSettled(s)
        let layer = s.document.activeLayerID
        drag(s, CGPoint(x: 20, y: 20), CGPoint(x: 30, y: 30)) { s.deleteSelectedLayers() }
        #expect(s.document.slices[0].rect != original[0].rect, "the move was committed before the delete")
        #expect(layer.flatMap { s.document.layer($0) } == nil)
        #expect(s.history.entries.count == steps + 2)
        expectSettled(s)
    }

    // MARK: Export Slices

    static func exportFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "chroma-slices-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aTIFFPastTheStripLimitCannotReplaceAnEarlierSlice() throws {
        let folder = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var doc = Document(size: IntSize(width: 25_001, height: 25_000), background: nil)
        doc.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 1, height: 1), name: "First"),
                      Slice(rect: IntRect(x: 1, y: 0, width: 25_000, height: 25_000), name: "Large")]
        let first = folder.appending(path: "Doc-First.tiff")
        let original = Data("previous export".utf8)
        try original.write(to: first)
        var options = ExportOptions()
        options.tiffCompression = .lzw
        do {
            _ = try SliceExport.write(doc, baseName: "Doc", format: .tiff, options: options, to: folder)
            Issue.record("Accepted a TIFF exceeding its strip limit")
        } catch {
            #expect(error.localizedDescription.contains("4 GiB"))
        }
        #expect(try Data(contentsOf: first) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [first.lastPathComponent])
    }

    @Test(arguments: [100_001, 300_002], [ExportFormat.tiff, .png, .jpeg])
    func oversizedSliceCannotExportTheWholeCanvasOrReplaceEarlierFiles(width: Int, format: ExportFormat) throws {
        let folder = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var doc = Document(size: IntSize(width: 300_004, height: 2), background: nil)
        doc.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 1, height: 1), name: "First"),
                      Slice(rect: IntRect(x: 1, y: 0, width: width, height: 1), name: "Wide")]
        let first = folder.appending(path: "Doc-First." + format.fileExtension)
        let original = Data("previous export".utf8)
        try original.write(to: first)
        var options = ExportOptions()
        options.sixteenBit = true
        #expect(throws: IOError.self) {
            try SliceExport.write(doc, baseName: "Doc", format: format, options: options, to: folder)
        }
        #expect(try Data(contentsOf: first) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [first.lastPathComponent])
    }

    @Test(arguments: [ExportFormat.png, .jpeg, .tiff])
    func exportSlicesWritesEachSliceOfTheFlattenedImage(_ format: ExportFormat) throws {
        var doc = Document(size: IntSize(width: 60, height: 40), background: RGBA(r: 1, g: 0, b: 0, a: 1))
        var blue = Layer.pixels("Blue")
        blue.withPixels { $0.surface.fill(premultiplied: RGBA(r: 0, g: 0, b: 1, a: 1).premultiplied, in: IntRect(x: 30, y: 0, width: 30, height: 40)) }
        doc.layers.append(blue)
        doc.slices = [Slice(rect: IntRect(x: 30, y: 0, width: 30, height: 40)),
                      Slice(rect: IntRect(x: 0, y: 0, width: 30, height: 20), name: "left")]
        let folder = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try SliceExport.write(doc, baseName: "Doc", format: format, to: folder)
        let ext = format.fileExtension
        #expect(urls.map(\.lastPathComponent) == ["Doc-left.\(ext)", "Doc-02.\(ext)"], "number order, names or numbers")
        let left = try DocumentIO.read(from: urls[0])
        let right = try DocumentIO.read(from: urls[1])
        #expect(left.size == IntSize(width: 30, height: 20))
        #expect(right.size == IntSize(width: 30, height: 40))
        let l = try #require(left.layers.first?.raster?.pixel(atDocument: IntPoint(x: 15, y: 10)))
        let r = try #require(right.layers.first?.raster?.pixel(atDocument: IntPoint(x: 15, y: 20)))
        #expect(l.x > 0.9 && l.z < 0.1, "the left slice is red")
        #expect(r.z > 0.9 && r.x < 0.1, "the right slice is the blue layer, flattened")
    }

    @Test func exportSlicesNamesGatesAndModes() throws {
        let folder = URL(fileURLWithPath: "/tmp")
        let named = [Slice(rect: IntRect(x: 0, y: 0, width: 4, height: 4), name: "a/b"),
                     Slice(rect: IntRect(x: 4, y: 0, width: 4, height: 4), name: "A/B")]
        #expect(SliceExport.destinations(named, baseName: "Doc", format: .png, in: folder).map(\.url.lastPathComponent)
                == ["Doc-a-b.png", "Doc-A-B-02.png"], "unsafe characters replaced, case-insensitive duplicates numbered")
        #expect(SliceExport.unavailableReason(colorMode: .rgb, slices: []) == "Draw slices with the Slice tool first.")
        #expect(SliceExport.unavailableReason(colorMode: .cmyk, slices: named) != nil)
        #expect(SliceExport.unavailableReason(colorMode: .grayscale, slices: named) == nil)

        var gray = Document(size: IntSize(width: 20, height: 20), pixelFormat: .rgba16f, background: RGBA(r: 0.5, g: 0.5, b: 0.5, a: 1))
        gray.convertColorMode(to: .grayscale, depth: .sixteen)
        gray.slices = [Slice(rect: IntRect(x: 2, y: 2, width: 8, height: 6))]
        let out = try Self.exportFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let urls = try SliceExport.write(gray, baseName: "Gray", format: .png, to: out)
        #expect(try DocumentIO.read(from: urls[0]).size == IntSize(width: 8, height: 6))

        var cmyk = Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk8, profile: try .generic())
        cmyk.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 4, height: 4))]
        #expect(throws: (any Error).self) { try SliceExport.write(cmyk, baseName: "Ink", format: .png, to: out) }
    }
}
