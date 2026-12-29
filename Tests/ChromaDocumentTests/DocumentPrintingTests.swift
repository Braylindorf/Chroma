import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// Prints through the real session and AppKit's print operation into PDF files, with every panel off, and reads the
/// files back. No test opens a panel, reaches a printer or changes a print setting.
@MainActor @Suite(.serialized) struct DocumentPrintingTests {
    private static let paper = CGSize(width: 612, height: 792)

    init() { _ = NSApplication.shared }

    // MARK: Size and placement

    @Test func actualSizeUsesBothPSDResolutions() throws {
        let size = IntSize(width: 300, height: 300)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writePSD(Self.solid(size, resolution: 300), flattened: PixelBuffer(size: size), to: url)
        var data = try Data(contentsOf: url)
        // ResolutionInfo starts with horizontal and vertical 16.16 ppi, each followed by display units.
        let axis = Data([1, 44, 0, 0, 0, 1, 0, 1])
        let record = try #require(data.range(of: axis + axis))
        data.replaceSubrange((record.lowerBound + 8)..<record.upperBound, with: [0, 150, 0, 0, 0, 1, 0, 1])
        try data.write(to: url)
        let document = try DocumentIO.read(from: url)
        #expect(PrintLayout.actualSize(of: document) == CGSize(width: 72, height: 144))
        let session = Self.session(document)
        session.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(session)
        Self.expect(print.inked(1), near: CGRect(x: (print.sheet.width - 72) / 2, y: (print.sheet.height - 144) / 2,
                                                 width: 72, height: 144))
    }

    @Test(arguments: [false, true], [IntSize(width: 400, height: 200), IntSize(width: 150, height: 450)])
    func scaleToFitFillsThePrintableAreaAndIsCentered(landscape: Bool, size: IntSize) throws {
        let s = Self.session(Self.solid(size, resolution: 300))
        let print = try Self.print(s, landscape: landscape)
        let page = print.sheet, area = print.printable
        let scale = min(area.width / Double(size.width), area.height / Double(size.height))
        let w = Double(size.width) * scale, h = Double(size.height) * scale
        let expected = CGRect(x: min(max((page.width - w) / 2, area.minX), area.maxX - w),
                              y: min(max((page.height - h) / 2, area.minY), area.maxY - h), width: w, height: h)
        #expect(print.pdf.numberOfPages == 1)
        #expect(print.box(1).size == page)
        Self.expect(print.inked(1), near: expected)
    }

    @Test(arguments: [72.0, 150, 300], [false, true])
    func actualSizeFollowsTheResolution(resolution: Double, landscape: Bool) throws {
        let size = IntSize(width: 300, height: 450)
        let s = Self.session(Self.solid(size, resolution: resolution))
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s, landscape: landscape)
        let w = 300 * 72 / resolution, h = 450 * 72 / resolution
        #expect(print.pdf.numberOfPages == 1)
        Self.expect(print.inked(1), near: CGRect(x: (print.sheet.width - w) / 2, y: (print.sheet.height - h) / 2, width: w, height: h))
    }

    @Test func withoutCenteringTheImageStartsAtThePrintableCorner() throws {
        let s = Self.session(Self.solid(IntSize(width: 100, height: 60), resolution: 72))
        s.printOptions = PrintOptions(scale: .actual, centered: false)
        let print = try Self.print(s)
        Self.expect(print.inked(1), near: CGRect(x: print.printable.minX, y: print.printable.maxY - 60, width: 100, height: 60))
    }

    @Test func pixelShapeAndPageSetupScaleReachThePaper() throws {
        var document = Self.solid(IntSize(width: 200, height: 100), resolution: 72)
        document.pixelAspectRatio = PixelAspectRatio(name: "Anamorphic 2:1 (2)", ratio: 2)
        let s = Self.session(document)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s) { $0.scalingFactor = 0.5 }
        Self.expect(print.inked(1), near: CGRect(x: 612 / 2 - 100, y: 792 / 2 - 25, width: 200, height: 50))
    }

    /// A letter-size design on letter paper is one sheet, though no printer reaches its edges.
    @Test func anImageOfThePapersSizeIsOnePage() throws {
        let s = Self.session(Self.solid(IntSize(width: 612, height: 792), resolution: 72))
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s)
        #expect(print.pdf.numberOfPages == 1)
        Self.expect(print.inked(1), near: CGRect(origin: .zero, size: Self.paper))
    }

    /// Every part of an image larger than the paper is on exactly one page, at the place and color it has on the canvas.
    @Test(arguments: [false, true])
    func actualSizeSpreadsOverPagesWithoutGapsOrRepeats(landscape: Bool) throws {
        let cell = 25, size = IntSize(width: 1300, height: 900)
        var document = Document(size: size, background: .white)
        func color(_ x: Int, _ y: Int) -> RGBA {
            RGBA(r: Float(x / cell) / 52, g: Float(y / cell) / 36, b: (x / cell + y / cell) % 2 == 0 ? 0.2 : 0.7, a: 1)
        }
        document.layers[0].withPixels { raster in
            for y in stride(from: 0, to: size.height, by: cell) {
                for x in stride(from: 0, to: size.width, by: cell) {
                    raster.surface.fill(premultiplied: color(x, y).premultiplied, in: IntRect(x: x, y: y, width: cell, height: cell))
                }
            }
        }
        let s = Self.session(document)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s, landscape: landscape)
        let area = print.printable
        let columns = Int((1300 / area.width).rounded(.up)), rows = Int((900 / area.height).rounded(.up))
        #expect(print.pdf.numberOfPages == columns * rows && columns * rows > 1)
        var seen: CGFloat = 0
        for page in 1...print.pdf.numberOfPages {
            let column = (page - 1) % columns, row = (page - 1) / columns
            let bitmap = print.bitmap(page, space: ColorProfile.sRGB.cgColorSpace)
            let shown = CGRect(x: Double(column) * area.width, y: Double(row) * area.height, width: area.width, height: area.height)
                .intersection(CGRect(x: 0, y: 0, width: 1300, height: 900))
            seen += shown.width * shown.height
            Self.expect(print.inked(page), near: CGRect(x: area.minX, y: area.maxY - shown.height, width: shown.width, height: shown.height))
            for y in stride(from: cell / 2, to: size.height, by: cell) where shown.insetBy(dx: 2, dy: 2).minY...shown.insetBy(dx: 2, dy: 2).maxY ~= Double(y) {
                for x in stride(from: cell / 2, to: size.width, by: cell) where shown.insetBy(dx: 2, dy: 2).minX...shown.insetBy(dx: 2, dy: 2).maxX ~= Double(x) {
                    let point = CGPoint(x: area.minX + Double(x) + 0.5 - shown.minX, y: area.maxY - (Double(y) + 0.5 - shown.minY))
                    let expected = color(x, y), actual = bitmap.color(at: point)
                    let off = zip(actual, [expected.r, expected.g, expected.b]).map { abs($0 - $1) }.max() ?? 1
                    #expect(off <= 3 / 255, "page \(page), pixel (\(x), \(y))")
                }
            }
        }
        #expect(abs(seen - 1300 * 900) < 1)
    }

    // MARK: Color

    @Test func transparencyIsPaperAndHiddenLayersAreAbsent() throws {
        var document = Document(size: IntSize(width: 200, height: 100), background: nil)
        document.layers[0].withPixels {
            $0.surface.fill(premultiplied: RGBA(r: 1, g: 0, b: 0, a: 1).premultiplied, in: IntRect(x: 0, y: 0, width: 50, height: 100))
            $0.surface.fill(premultiplied: RGBA(r: 0, g: 0, b: 1, a: 0.5).premultiplied, in: IntRect(x: 50, y: 0, width: 50, height: 100))
        }
        var hidden = Layer(name: "Hidden", content: .solidColor(.black))
        hidden.isVisible = false
        document.layers.append(hidden)
        document.guides = [Guide(orientation: .vertical, position: 150)]
        document.selection = Selection(rect: IntRect(x: 0, y: 0, width: 20, height: 20), canvas: document.size)
        let s = Self.session(document)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s)
        let bitmap = print.bitmap(1, space: ColorProfile.sRGB.cgColorSpace)
        let left = (612 - 200) / 2.0
        #expect(bitmap.color(at: CGPoint(x: left + 25, y: 396)) == [1, 0, 0])
        let half = bitmap.color(at: CGPoint(x: left + 75, y: 396))
        #expect(abs(half[0] - 0.5) < 0.01 && abs(half[1] - 0.5) < 0.01 && half[2] == 1)
        for x in stride(from: 104.0, to: 198, by: 2) {
            #expect(bitmap.color(at: CGPoint(x: left + x, y: 396)) == [1, 1, 1], "nothing prints at \(x)")
        }
    }

    struct Mode: CustomTestStringConvertible, Sendable {
        var mode: ColorMode
        var depth: BitDepth
        var profile = ColorProfile.sRGB
        var testDescription: String { "\(mode.shortName) \(depth.rawValue)-bit \(profile.displayName)" }
    }

    nonisolated static let modes: [Mode] = [
        Mode(mode: .rgb, depth: .eight), Mode(mode: .rgb, depth: .sixteen), Mode(mode: .rgb, depth: .thirtyTwo),
        Mode(mode: .rgb, depth: .eight, profile: .displayP3), Mode(mode: .rgb, depth: .sixteen, profile: .displayP3),
        Mode(mode: .rgb, depth: .eight, profile: .adobeRGB),
        Mode(mode: .grayscale, depth: .eight), Mode(mode: .grayscale, depth: .sixteen), Mode(mode: .grayscale, depth: .thirtyTwo),
        Mode(mode: .lab, depth: .eight), Mode(mode: .lab, depth: .sixteen), Mode(mode: .bitmap, depth: .one),
    ]

    /// The page is read back in the document's own space, so a lost or replaced profile shows as a shifted color.
    @Test(arguments: modes) func colorsMatchTheComposite(_ mode: Mode) throws {
        let app = AppModel()
        let s = app.createDocument(NewDocumentSpec(size: IntSize(width: 240, height: 80), resolution: 72, colorProfile: mode.profile,
                                                   background: .white, colorMode: mode.mode, bitDepth: mode.depth))
        let colors: [RGBA] = [RGBA(r: 0.9, g: 0.2, b: 0.1, a: 1), RGBA(r: 0.1, g: 0.8, b: 0.3, a: 1), RGBA(r: 0.15, g: 0.25, b: 0.95, a: 1),
                              RGBA(r: 0.5, g: 0.5, b: 0.5, a: 1), RGBA(r: 0.05, g: 0.04, b: 0.06, a: 1), RGBA(r: 0.97, g: 0.9, b: 0.4, a: 1)]
        s.performImmediately("Colors") { document in
            document.layers[0].withPixels { raster in
                for (i, color) in colors.enumerated() {
                    let gray = mode.mode == .grayscale || mode.mode == .bitmap
                    let stored = gray ? RGBA(white: mode.mode == .bitmap ? (color.g > 0.5 ? 1 : 0) : color.g) : color
                    raster.surface.fill(premultiplied: stored.premultiplied, in: IntRect(x: i * 40, y: 0, width: 40, height: 80))
                }
            }
        }
        let document = s.document
        #expect(document.colorMode == mode.mode && document.bitDepth == mode.depth)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s)
        let images = print.images(1)
        #expect(images.count == 1)
        let image = try #require(images.first)
        #expect(image.bits == (mode.depth.rawValue > 8 ? 16 : 8))
        #expect(image.components == (document.usesGrayProfile ? 1 : 3))
        #expect(image.profile != nil, "the page carries a profile for the printer")
        let space = document.usesGrayProfile ? document.colorProfile.cgColorSpace : document.colorSpace
        let bitmap = print.bitmap(1, space: space)
        for i in colors.indices {
            let composite = try #require(try s.compositor.samplePrecise(document, in: IntRect(x: i * 40 + 20, y: 40, width: 1, height: 1)).colors.first)
            let actual = bitmap.color(at: CGPoint(x: 612 / 2 - 120 + Double(i) * 40 + 20.5, y: 396.5))
            let expected = document.usesGrayProfile ? [composite.x] : [composite.x, composite.y, composite.z]
            for (a, e) in zip(actual, expected) {
                #expect(abs(a - e) <= 2.5 / 255, "color \(i): printed \(actual), composite \(expected)")
            }
        }
    }

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16])
    func nativeInksKeepTheirPlatesAndProfile(format: CMYKFormat) throws {
        let profile = try CMYKProfile.generic()
        var document = Document(size: IntSize(width: 160, height: 80), inkFormat: format, profile: profile, background: nil)
        let maximum = Float(format.maximum)
        let inks: [SIMD4<Float>] = [SIMD4(0.8, 0.1, 0, 0), SIMD4(0, 0, 0, 1), SIMD4(0.2, 0.6, 0.9, 0.3)]
        document.layers[0].withInks { raster in
            for (i, ink) in inks.enumerated() {
                raster.fill(IntRect(x: i * 40, y: 0, width: 40, height: 80),
                            with: CMYKSample(ink: SIMD4<UInt16>((ink * maximum).rounded(.toNearestOrAwayFromZero)), alpha: UInt16(i == 2 ? (maximum / 2).rounded() : maximum)))
            }
        }
        var hidden = document.layers[0]
        hidden.isVisible = false
        hidden = Layer(name: "Hidden", content: hidden.content)
        hidden.isVisible = false
        hidden.withInks { $0.fill(document.bounds, with: CMYKSample(ink: SIMD4(repeating: format.maximum), alpha: format.maximum)) }
        document.layers.append(hidden)
        let s = Self.session(document)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s)
        let image = try #require(print.images(1).first)
        #expect(image.components == 4 && image.bits == format.depth.rawValue)
        #expect(image.profile == profile.bytes, "the page keeps the working profile byte for byte")
        let bitmap = print.bitmap(1, space: try #require(CGColorSpace(iccData: profile.bytes as CFData)))
        for (i, ink) in (inks + [SIMD4<Float>.zero]).enumerated() {
            let actual = bitmap.color(at: CGPoint(x: 612 / 2 - 80 + Double(i) * 40 + 20.5, y: 396.5))
            let expected = i == 2 ? ink / 2 : ink
            for c in 0..<4 { #expect(abs(actual[c] - expected[c]) <= 2 / 255, "swatch \(i): \(actual), expected \(expected)") }
        }
    }

    // MARK: Size and cancelling

    /// Paper can't show 1500 pixels in an inch, so the page gets an average of them instead of all of them.
    @Test func anImageFarFinerThanThePageIsAveraged() throws {
        let size = IntSize(width: 12_001, height: 121)
        var document = Document(size: size, background: .white)
        document.layers[0].withPixels { raster in
            for x in stride(from: 0, to: 6000, by: 2) {
                raster.surface.fill(premultiplied: RGBA.black.premultiplied, in: IntRect(x: x, y: 0, width: 1, height: size.height))
            }
        }
        let print = try Self.print(Self.session(document))
        let image = try #require(print.images(1).first)
        let inches = print.printable.width / 72, block = Int(12_001 / inches / 600)
        #expect(block >= 2)
        #expect(image.width == (size.width + block - 1) / block && image.height == (size.height + block - 1) / block)
        let bitmap = print.bitmap(1, space: ColorProfile.sRGB.cgColorSpace)
        let area = print.printable
        #expect(abs(bitmap.color(at: CGPoint(x: area.minX + area.width / 4, y: 396))[0] - 0.5) < 0.02)
        #expect(bitmap.color(at: CGPoint(x: area.minX + area.width * 0.75, y: 396)) == [1, 1, 1])
        Self.expect(print.inked(1), near: CGRect(x: area.minX, y: 396 - 121 * area.width / 12_001 / 2,
                                                 width: area.width * 6000 / 12_001, height: 121 * area.width / 12_001))
    }

    @Test func pagesAreDrawnAwayFromTheMainThreadFromASnapshot() async throws {
        let s = Self.session(Self.solid(IntSize(width: 1500, height: 1000), resolution: 300))
        let window = Self.window(), url = Self.url()
        defer { try? FileManager.default.removeItem(at: url) }
        var result: Bool?
        DocumentPrinting.run(s, in: window, info: Self.info(url), showsPanels: false) { result = $0 }
        #expect(s.isPrinting && result == nil, "the call returns while the page is still to be drawn")
        DocumentPrinting.run(s, in: window, info: Self.info(url), showsPanels: false) { #expect(!$0) }
        #expect(s.statusMessage == "Printing is already open for this document.")
        s.performImmediately("White") { document in
            document.layers[0].withPixels { $0.surface.fill(premultiplied: RGBA.white.premultiplied, in: IntRect(x: 0, y: 0, width: 1500, height: 1000)) }
        }
        #expect(await eventually { result != nil })
        #expect(result == true && !s.isPrinting)
        let print = try #require(Printout(url))
        #expect(print.bitmap(1, space: ColorProfile.sRGB.cgColorSpace).color(at: CGPoint(x: 306, y: 396))[0] < 0.2,
                "the print shows the document as it was asked for")
    }

    /// AppKit's progress sheet cancels by changing the job's disposition, which the page reads between bands of rows.
    /// These checks stay outside a running operation: away from a file destination AppKit can ask for a printer.
    @Test func cancellingStopsInTheMiddleOfAPage() throws {
        let document = Self.solid(IntSize(width: 600, height: 4000), resolution: 300)
        var bands = 0
        let raster = try PrintRaster(document, region: document.bounds, isCancelled: { bands += 1; return bands == 3 }) {
            try Compositor.printSource(for: document, in: $0)
        }
        let context = try #require(CGContext(data: nil, width: 60, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: ColorProfile.sRGB.cgColorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(raster.image, in: CGRect(x: 0, y: 0, width: 60, height: 400))
        #expect(throws: CancellationError.self) { try raster.checkError() }
        #expect(bands == 3, "nothing is composited after the cancel")
    }

    @Test func aCancelledPrintDrawsAndRemembersNothing() throws {
        let s = Self.session(Self.solid(IntSize(width: 300, height: 300), resolution: 72))
        let job = PrintJob(s.committedDocument, options: PrintOptions(scale: .actual)), info = Self.info(Self.url())
        _ = job.layOut(for: info)
        info.jobDisposition = .cancel
        let url = Self.url(), before = State(s)
        defer { try? FileManager.default.removeItem(at: url) }
        let page = try #require(Self.draw(job, for: CurrentPrint(info: info, isPreview: false), to: url))
        #expect(page.inked(1).isNull && job.failure == nil)
        s.isPrinting = true
        DocumentPrinting.finish(s, job, info: info, success: false, in: nil, alert: false)
        #expect(!s.isPrinting && s.printInfo == nil && s.printOptions == nil && s.statusMessage == nil)
        #expect(s.app.printOptions == PrintOptions() && State(s) == before)
    }

    /// A page that can't be drawn cancels the print, so no sheet comes out half finished.
    @Test func aFailedPageCancelsThePrintAndSaysSo() throws {
        var document = Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk8, profile: try .generic(), background: nil)
        document.layers.append(Layer(name: "RGB", content: .solidColor(.black)))
        let s = Self.session(document), job = PrintJob(document, options: PrintOptions()), url = Self.url()
        let operation = NSPrintOperation(view: PrintView(job), printInfo: Self.info(url))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        #expect(!operation.run() && job.failure != nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        DocumentPrinting.finish(s, job, info: operation.printInfo, success: false, in: nil, alert: false)
        #expect(s.statusMessage == "Couldn't print “Print”")
    }

    // MARK: The document, its settings and the print panel's own controls

    private struct State: Equatable {
        var history: [UUID], index: Int, dirty: Bool, revision: UInt64, structure: Int
        @MainActor init(_ s: EditorSession) {
            history = s.history.entries.map(\.id)
            index = s.history.currentIndex
            dirty = s.isDirty
            revision = s.documentRevision
            structure = s.structureRevision
        }
    }

    @Test(arguments: [false, true]) func printingLeavesTheDocumentAlone(edited: Bool) throws {
        let s = Self.session(Self.solid(IntSize(width: 40, height: 40), resolution: 72))
        if edited { s.newLayer() }
        let before = State(s)
        _ = try Self.print(s)
        #expect(State(s) == before && s.isDirty == edited)
    }

    /// A stroke still under the pen is part of the picture, so it commits first, as it does for Save.
    @Test func unfinishedWorkSettlesBeforeThePage() throws {
        let app = AppModel()
        let s = app.adopt(Document(size: IntSize(width: 200, height: 200), background: .white), name: "Pending")
        app.toolOptions.paint.brush.diameter = 60
        app.toolOptions.paint.brush.hardness = 1
        s.selectTool(.brush)
        let brush = s.activeTool, steps = s.history.entries.count
        brush.mouseDown(ToolEvent(location: CGPoint(x: 150, y: 145)), s)
        brush.mouseDragged(ToolEvent(location: CGPoint(x: 150, y: 160)), s)
        #expect(s.history.entries.count == steps)
        s.printOptions = PrintOptions(scale: .actual)
        let print = try Self.print(s)
        #expect(s.history.entries.count == steps + 1 && !brush.hasPendingState)
        let bitmap = print.bitmap(1, space: ColorProfile.sRGB.cgColorSpace)
        #expect(bitmap.color(at: CGPoint(x: 306 - 100 + 150, y: 396 + 100 - 150))[0] < 0.1, "the stroke is on the page")
    }

    @Test func aConversionHoldsPrintingBack() {
        let s = Self.session(Self.solid(IntSize(width: 8, height: 8), resolution: 72))
        s.isConvertingMode = true
        var result: Bool?
        let url = Self.url()
        #expect(DocumentPrinting.run(s, in: nil, info: Self.info(url), showsPanels: false) { result = $0 } == nil)
        #expect(result == false && s.statusMessage == "Wait for the running conversion to finish.")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func theEngineRefusesAnInvalidInkDocument() throws {
        var document = Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk8, profile: try .generic(), background: nil)
        document.layers.append(Layer(name: "RGB", content: .solidColor(.black)))
        #expect(throws: (any Error).self) { try PrintRaster.validate(document) }
        let s = Self.session(document), url = Self.url()
        var result: Bool?
        DocumentPrinting.run(s, in: nil, info: Self.info(url), showsPanels: false) { result = $0 }
        #expect(result == false && s.statusMessage == "Couldn't print “\(s.displayName)”")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func settingsStayWithEachDocumentAndTheScaleLastsForTheRun() throws {
        let app = AppModel()
        let wide = app.adopt(Self.solid(IntSize(width: 40, height: 20), resolution: 72), name: "Wide")
        let tall = app.adopt(Self.solid(IntSize(width: 20, height: 40), resolution: 72), name: "Tall")
        let shared = NSPrintInfo.shared, orientation = shared.orientation, size = shared.paperSize
        #expect(DocumentPrinting.printInfo(for: wide).orientation == .landscape, "the paper starts turned to the image")
        #expect(DocumentPrinting.printInfo(for: tall).orientation == .portrait)
        #expect(app.printOptions == PrintOptions(scale: .fit, centered: true))

        wide.printOptions = PrintOptions(scale: .actual, centered: false)
        _ = try Self.print(wide) { $0.paperSize = NSSize(width: 420, height: 595); $0.dictionary()[NSPrintInfo.AttributeKey.copies] = 3 }
        let kept = DocumentPrinting.printInfo(for: wide)
        #expect(kept.paperSize == NSSize(width: 420, height: 595))
        #expect(kept.jobDisposition == .spool && kept.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] == nil)
        #expect(kept.dictionary()[NSPrintInfo.AttributeKey.copies] as? Int == 1)
        #expect(tall.printInfo == nil && tall.printOptions == nil)
        #expect(app.printOptions.scale == .actual, "the next document starts with the last scale")
        #expect(AppModel().printOptions.scale == .fit)
        #expect(shared.orientation == orientation && shared.paperSize == size, "the Mac's own settings are untouched")
    }

    @Test func thePanelsControlsChangeThePages() throws {
        let job = PrintJob(Self.solid(IntSize(width: 1300, height: 900), resolution: 150), options: PrintOptions())
        let info = Self.info(Self.url())
        _ = job.layOut(for: info)
        let accessory = PrintAccessory(job)
        accessory.representedObject = info
        let window = Self.window()
        window.contentView = accessory.view
        func buttons(_ view: NSView) -> [NSButton] { view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons($0) } }
        func button(_ title: String) throws -> NSButton { try #require(buttons(accessory.view).first { $0.accessibilityLabel() == title || $0.title == title }) }
        func summary() -> String { accessory.view.subviews.compactMap { $0 as? NSTextField }.first?.stringValue ?? "" }
        let fit = try button("Scale to fit"), actual = try button("Actual size (150 ppi)"), center = try button("Center on page")
        #expect([fit, actual, center].allSatisfy { $0.toolTip?.isEmpty == false && $0.isEnabled })
        #expect(fit.state == .on && actual.state == .off && center.state == .on)
        #expect(summary().hasSuffix("on one page"))
        #expect(accessory.keyPathsForValuesAffectingPreview() == ["revision"])

        var changes = 0
        let watch = accessory.observe(\.revision) { _, _ in MainActor.assumeIsolated { changes += 1 } }
        defer { watch.invalidate() }
        actual.performClick(nil)
        #expect(job.options == PrintOptions(scale: .actual, centered: true) && changes == 1, "the preview is asked to follow")
        #expect(fit.state == .off && actual.state == .on)
        #expect(summary().hasSuffix("on 2 pages, 2 across and 1 down"))
        center.performClick(nil)
        #expect(job.options.centered == false && changes == 2)
        #expect(accessory.localizedSummaryItems().map { $0[.itemDescription] } == ["Actual size (150 ppi)", "Top left"])

        info.paperSize = NSSize(width: 300, height: 400)
        _ = job.layOut(for: info)
        accessory.refresh()
        #expect(!center.isEnabled && center.toolTip == "The image is larger than the page in both directions.")
        #expect(PrintAccessory.describe(try #require(job.layout), locale: Locale(identifier: "en_US")).hasPrefix("8.67 × 6 in"))
        #expect(PrintAccessory.describe(try #require(job.layout), locale: Locale(identifier: "de_DE")).hasPrefix("22.01 × 15.24 cm"))
    }

    /// The panel's preview asks for a quick rendering and gets the small picture, placed as the page will be.
    @Test func thePreviewIsASmallPictureInTheSamePlace() async throws {
        let document = Self.solid(IntSize(width: 2400, height: 600), resolution: 300)
        let job = PrintJob(document, options: PrintOptions())
        var ready = false
        _ = job.startPreview { ready = true }
        #expect(await eventually { ready })
        let url = Self.url(), info = Self.info(url)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = job.layOut(for: info)
        let preview = try #require(Self.draw(job, for: CurrentPrint(info: info, isPreview: true), to: url))
        #expect(try #require(preview.images(1).first).width == 2048)
        Self.expect(preview.inked(1), near: try Self.print(Self.session(document)).inked(1))
    }

    // MARK: Helpers

    private static func solid(_ size: IntSize, resolution: Double) -> Document {
        Document(size: size, resolution: resolution, background: RGBA(r: 0.1, g: 0.1, b: 0.1, a: 1))
    }

    private static func session(_ document: Document) -> EditorSession { AppModel().adopt(document, name: "Print") }

    private static func url() -> URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".pdf") }

    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
    }

    /// Letter paper, saved to `url` in place of a printer.
    private static func info(_ url: URL, landscape: Bool = false) -> NSPrintInfo {
        let info = NSPrintInfo()
        info.paperSize = paper
        info.orientation = landscape ? .landscape : .portrait
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        return info
    }

    private static func print(_ s: EditorSession, landscape: Bool = false, _ change: (NSPrintInfo) -> Void = { _ in }) throws -> Printout {
        let url = url()
        defer { try? FileManager.default.removeItem(at: url) }
        let info = info(url, landscape: landscape)
        change(info)
        var result: Bool?
        DocumentPrinting.run(s, in: nil, info: info, showsPanels: false) { result = $0 }
        #expect(result == true && !s.isPrinting)
        var print = try #require(Printout(url))
        print.sheet = info.paperSize
        print.printable = info.imageablePageBounds
        return print
    }

    /// Draws the first page into a PDF without a print operation.
    private static func draw(_ job: PrintJob, for print: CurrentPrint, to url: URL) -> Printout? {
        var box = CGRect(origin: .zero, size: job.layout?.paper ?? paper)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        job.draw(page: 1, in: context, for: print)
        context.endPDFPage()
        context.closePDF()
        return Printout(url)
    }

    private static func expect(_ actual: CGRect, near expected: CGRect, sourceLocation: SourceLocation = #_sourceLocation) {
        let off = max(abs(actual.minX - expected.minX), abs(actual.maxX - expected.maxX),
                      abs(actual.minY - expected.minY), abs(actual.maxY - expected.maxY))
        #expect(off <= 1, "printed at \(actual), expected \(expected)", sourceLocation: sourceLocation)
    }
}

/// A printed PDF, read back with Core Graphics.
private struct Printout {
    let pdf: CGPDFDocument
    var sheet = CGSize.zero
    var printable = CGRect.zero

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url), let provider = CGDataProvider(data: data as CFData),
              let pdf = CGPDFDocument(provider) else { return nil }
        self.pdf = pdf
    }

    func box(_ page: Int) -> CGRect { pdf.page(at: page)?.getBoxRect(.mediaBox) ?? .zero }

    struct Bitmap {
        static let scale = 2
        let width: Int, height: Int, stride: Int, components: Int, bytes: [UInt8]

        /// Device codes at a point of the page, from 0 to 1.
        func color(at point: CGPoint) -> [Float] {
            let x = min(max(Int(point.x * Double(Self.scale)), 0), width - 1)
            let y = min(max(height - 1 - Int(point.y * Double(Self.scale)), 0), height - 1)
            return (0..<components).map { Float(bytes[(y * width + x) * stride + $0]) / 255 }
        }
    }

    func bitmap(_ page: Int, space: CGColorSpace) -> Bitmap {
        let box = box(page), scale = Bitmap.scale
        let width = Int(box.width) * scale, height = Int(box.height) * scale
        let components = space.numberOfComponents, stride = components == 1 ? 1 : 4
        var bytes = [UInt8](repeating: 0, count: width * height * stride)
        bytes.withUnsafeMutableBytes { raw in
            let alpha: CGImageAlphaInfo = components == 3 ? .noneSkipLast : .none
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * stride, space: space, bitmapInfo: alpha.rawValue),
                  let page = pdf.page(at: page) else { return }
            let white = components == 4 ? [0, 0, 0, 0, 1] : [CGFloat](repeating: 1, count: components + 1)
            if let paper = CGColor(colorSpace: space, components: white) { context.setFillColor(paper) }
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.drawPDFPage(page)
        }
        return Bitmap(width: width, height: height, stride: stride, components: components, bytes: bytes)
    }

    /// The bounds of everything that isn't paper, in points from the bottom left.
    func inked(_ page: Int) -> CGRect {
        let bitmap = bitmap(page, space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!)
        var left = bitmap.width, right = -1, top = bitmap.height, bottom = -1
        for y in 0..<bitmap.height {
            for x in 0..<bitmap.width where bitmap.bytes[y * bitmap.width + x] < 250 {
                left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            }
        }
        guard right >= left else { return .null }
        let scale = Double(Bitmap.scale)
        return CGRect(x: Double(left) / scale, y: Double(bitmap.height - 1 - bottom) / scale,
                      width: Double(right - left + 1) / scale, height: Double(bottom - top + 1) / scale)
    }

    struct Image { var width: Int, height: Int, bits: Int, components: Int, profile: Data? }

    /// The images the page draws, from the file's own dictionaries.
    func images(_ page: Int) -> [Image] {
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?
        guard let dictionary = pdf.page(at: page)?.dictionary,
              CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return [] }
        var images: [Image] = []
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream, let info = CGPDFStreamGetDictionary(stream) else { return true }
            func integer(_ key: String) -> Int {
                var value: CGPDFInteger = 0
                return CGPDFDictionaryGetInteger(info, key, &value) ? value : 0
            }
            var image = Image(width: integer("Width"), height: integer("Height"), bits: integer("BitsPerComponent"), components: 0, profile: nil)
            var space: CGPDFArrayRef?, icc: CGPDFStreamRef?
            if CGPDFDictionaryGetArray(info, "ColorSpace", &space), let space, CGPDFArrayGetStream(space, 1, &icc), let icc,
               let tags = CGPDFStreamGetDictionary(icc) {
                var count: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(tags, "N", &count) { image.components = count }
                var format = CGPDFDataFormat.raw
                image.profile = CGPDFStreamCopyData(icc, &format) as Data?
            }
            images.append(image)
            return true
        }, nil)
        return images
    }
}
