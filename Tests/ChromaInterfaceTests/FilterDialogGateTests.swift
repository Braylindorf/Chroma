import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Filter menu ▸ dialog ▸ live preview ▸ OK, through the real session in the modes that gate filters.
@MainActor @Suite struct FilterDialogGateTests {
    nonisolated static let dialogKinds = FilterKind.allCases.filter { !$0.isParameterless }
    static let size = IntSize(width: 48, height: 40)

    private func exactSession(_ mode: ColorMode) -> EditorSession {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: Self.size)) { p, _ in
            let gray = UInt16((p.x * 7127 + p.y * 3191) % 65521)
            guard mode == .rgb else { return SIMD4(gray, gray, gray, .max) }
            return SIMD4(gray, UInt16((p.x * 4481 + p.y * 2511) % 65521), UInt16((p.x * 141 + p.y * 1877) % 65521), .max)
        }
        var document = Document(size: Self.size, pixelFormat: .rgba16u, layers: [Layer(name: "Exact", content: .pixels(raster))])
        document.colorMode = mode
        return EditorSession(document: document, name: "Filter dialogs", app: AppModel())
    }

    private func words(_ session: EditorSession) throws -> [SIMD4<UInt16>] {
        let raster = try #require(session.document.activeLayer?.raster)
        #expect(raster.surface.format == .rgba16u)
        return try (0..<Self.size.height).flatMap { y in
            try (0..<Self.size.width).map { x in try #require(raster.exact16Pixel(at: IntPoint(x: x, y: y))) }
        }
    }

    @Test(arguments: [ColorMode.rgb, .grayscale], dialogKinds)
    func everyFilterDialogOpensInSixteenBit(mode: ColorMode, kind: FilterKind) {
        let session = exactSession(mode)
        #expect(session.document.bitDepth == .sixteen)
        #expect(session.filterReason(kind, observed: true) == nil)
        session.runFilter(kind)
        #expect(session.activeDialog == .filter(kind))
        #expect(session.statusMessage == nil)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale], [
        Filter.gaussianBlur(radius: 3), .unsharpMask(amount: 170, radius: 1.5, threshold: 0), .mosaic(cellSize: 5),
    ])
    func filterDialogPreviewsAndCommitsOneSixteenBitStep(mode: ColorMode, filter: Filter) async throws {
        let session = exactSession(mode)
        let original = try words(session)
        let steps = session.history.entries.count
        session.runFilter(filter.kind)
        try #require(session.activeDialog == .filter(filter.kind))

        // The calls FilterDialog makes on appearing, on each change and for OK.
        let engine = session.filterEngine
        func edit(_ filter: Filter) -> LayerPreview.Edit {
            LayerPreview.Edit(pixels: { try engine.apply(filter, to: &$0, canvas: $1, selection: $2, mode: mode) })
        }
        let preview = LayerPreview()
        #expect(preview.begin(session) == nil)
        preview.update(session, delay: .zero, edit(filter))
        for _ in 0..<500 {
            if try words(session) != original { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let previewed = try words(session)
        #expect(previewed != original)
        #expect(session.history.entries.count == steps)

        var isDone = false
        preview.commit(session, name: filter.kind.displayName, edit(filter)) { isDone = true }
        #expect(isDone)
        #expect(preview.error == nil)
        session.activeDialog = nil
        #expect(try words(session) == previewed)
        if mode == .grayscale { #expect(previewed.allSatisfy { $0.x == $0.y && $0.x == $0.z }) }
        #expect(session.history.entries.count == steps + 1)
        #expect(session.history.current.name == filter.kind.displayName)
        session.undo()
        #expect(try words(session) == original)
        session.redo()
        #expect(try words(session) == previewed)
    }

    @Test func newSettingsWithPreviewOffCanRecoverFromAFailedPreview() async throws {
        let session = exactSession(.rgb)
        let original = try words(session), steps = session.history.entries.count
        let preview = LayerPreview()
        try #require(preview.begin(session) == nil)
        let bad = LayerPreview.Edit(pixels: { _, _, _ in throw FilterError.notEditable("Invalid settings") })
        preview.update(session, delay: .zero, bad)
        try #require(await eventually { preview.error != nil })
        preview.setEnabled(false, session, bad)
        #expect(preview.okDisabledReason != nil)

        let engine = session.filterEngine
        let good = LayerPreview.Edit(pixels: { try engine.apply(.mosaic(cellSize: 5), to: &$0, canvas: $1, selection: $2, mode: .rgb) })
        preview.update(session, good)
        #expect(preview.okDisabledReason == nil)
        #expect(try words(session) == original)
        var done = false
        preview.commit(session, name: "Mosaic", good) { done = true }
        try #require(await eventually { !preview.isCommitting })
        #expect(done && session.history.entries.count == steps + 1)
        #expect(try words(session) != original)
        session.undo()
        #expect(try words(session) == original)
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func nativeInksRefuseFiltersAtEveryEntry(depth: BitDepth) throws {
        let session = AppModel().createDocument(.init(size: Self.size, colorMode: .cmyk, bitDepth: depth))
        try #require(session.document.inkFormat != nil)
        let reason = "Filters are unavailable for native CMYK plates."
        let entry = session.history.current.id
        for kind in FilterKind.allCases {
            #expect(session.filterReason(kind, observed: true) == reason)
            for enter in [{ session.runFilter(kind) }, { session.activeDialog = .filter(kind) },
                          { session.applyFilter(kind.defaultValue()) }] {
                session.statusMessage = nil
                enter()
                #expect(session.activeDialog == nil)
                #expect(session.statusMessage == reason)
            }
        }
        #expect(session.history.current.id == entry)
        // The filter engine edits color rasters only, and a plate layer has none to give it.
        #expect(session.document.activeLayer?.inkRaster != nil && session.document.activeLayer?.raster == nil)
    }

    @Test(arguments: CMYKFormat.allCases)
    func nativeInksAllowCanvasSizeAndGateResamplingDialogs(format: CMYKFormat) throws {
        let app = AppModel(swatchDefaults: TestDefaults.make("ink-geometry-dialogs"))
        let doc = Document(size: Self.size, inkFormat: format, profile: try .generic())
        let session = EditorSession(document: doc, name: "Ink geometry dialogs", app: app)
        session.activeDialog = .canvasSize
        #expect(session.activeDialog == .canvasSize)
        session.activeDialog = nil
        for (dialog, operation) in [(DialogRequest.imageSize, InkOperation.imageSize), (.rotateCanvas, .rotate)] {
            session.activeDialog = dialog
            #expect(session.activeDialog == nil)
            #expect(session.statusMessage == session.inkReason(operation))
        }
    }

    @Test func pixelEditReasonsOnlyAskToRasterizeLayersThatCanBeRasterized() throws {
        let space = ColorProfile.sRGB.cgColorSpace
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 4, y: 4, width: 16, height: 16), fill: .black)
        let text = TextContent(string: "Type", fontName: "Helvetica", fontSize: 16, color: .black, origin: CGPoint(x: 4, y: 20))
        let pattern = ChromaCore.Pattern(name: "Tile", width: 1, height: 1, rgba8: Data([0, 0, 0, 255]))
        let cases: [(layer: Layer, canRasterize: Bool)] = [
            (Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space, format: .rgba8))), true),
            (Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space, format: .rgba8))), true),
            (Layer(name: "Solid", content: .solidColor(.black)), true),
            (Layer(name: "Gradient", content: .gradientFill(GradientFill(gradient: .blackWhite))), true),
            (Layer(name: "Pattern", content: .patternFill(PatternFill(pattern: pattern))), true),
            (.group("Group", children: [.pixels("Child")]), false),
            (.artboard("Board", Artboard(rect: IntRect(size: Self.size)), children: [.pixels("Child")]), false),
            (Layer(name: "Levels", content: .adjustment(AdjustmentKind.levels.defaultValue)), false),
        ]
        let pixelDoc = Document(size: Self.size, layers: [.pixels("Pixels")])
        let pixelSession = EditorSession(document: pixelDoc, name: "Pixel layer", app: AppModel())
        #expect(pixelSession.availability.exactPixelEdit == nil && pixelSession.availability.filterTarget == nil && pixelSession.pixelEditProblem == nil)

        for (layer, canRasterize) in cases {
            let doc = Document(size: Self.size, layers: [.pixels("Base"), layer])
            let s = EditorSession(document: doc, name: "Pixel edit reasons", app: AppModel())
            s.selectLayer(layer.id)
            s.paintTarget = .pixels
            #expect((s.availability.rasterize == nil) == canRasterize, "\(layer.name)")
            let expected = canRasterize
                ? "“\(layer.name)” isn't a pixel layer. Rasterize it first."
                : "“\(layer.name)” isn't a pixel layer. Select a pixel layer."
            #expect(s.availability.exactPixelEdit == expected, "\(layer.name)")
            #expect(s.availability.needsPixelLayer == expected, "\(layer.name)")
            #expect(s.availability.fill == expected, "\(layer.name)")
            #expect(s.availability.filterTarget == expected, "\(layer.name)")
            #expect(s.pixelEditProblem == expected, "\(layer.name)")
            s.statusMessage = nil
            s.editActivePixels("Test") { _, _ in Issue.record("edited non-pixel layer \(layer.name)") }
            #expect(s.statusMessage == expected, "\(layer.name)")
            #expect(expected.contains("Rasterize") == canRasterize, "\(layer.name)")
        }
    }
}
