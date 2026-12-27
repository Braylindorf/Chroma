import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import PrismColorCatalog
import Testing

@MainActor @Suite(.serialized) struct Exact16ConversionBenchmark {
    enum Operation: String {
        case rgb, gray, ink, mask, filter, adjustment, canvas, solarize, desaturate, boxBlur, levels
        case flatten, mergeDown, mergeVisible, copyMerged, contentAwareFill
    }
    nonisolated static let operation = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_CONVERSION"]
        .flatMap(Operation.init(rawValue:))

    @Test(.enabled(if: operation != nil))
    func project() throws {
        let operation = try #require(Self.operation)
        var document = ResourceBenchmarks.makeProject("complex")
        let format = document.pixelFormat
        if operation == .gray {
            document = try document.convertingGrayMode(to: .grayscale, depth: .sixteen, profile: .genericGray())
        }
        if operation == .ink {
            for i in document.layers.indices { makeInkCompatible(&document.layers[i], format: format) }
        }
        if [.filter, .adjustment, .solarize, .desaturate, .boxBlur, .levels,
            .flatten, .mergeDown, .mergeVisible, .copyMerged].contains(operation) {
            // The canvas has already initialized Metal before a person invokes the command.
            _ = MetalContext.shared
        }
        let before = Bench.footprintMB()
        let start = ContinuousClock.now
        let output: Document
        switch operation {
        case .rgb:
            output = try document.convertingRGBProfile(to: .adobeRGB)
        case .gray:
            let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
            let resolved = try #require(CatalogResolver(files: []).resolve(entry).availableICC)
            let destination = try WorkingColorProfile(bytes: resolved.bytes, origin: .assigned)
            output = try document.convertingGrayProfile(to: destination)
        case .ink:
            output = try document.convertedInks(profile: .generic(), format: .cmyk16)
        case .filter, .adjustment, .solarize, .desaturate, .boxBlur, .levels:
            let engine = FilterEngine()
            var edited = document
            try edited.layers[0].withPixels { raster in
                switch operation {
                case .filter:
                    try engine.apply(.gaussianBlur(radius: 4), to: &raster, canvas: document.size, selection: nil)
                case .solarize:
                    try engine.apply(.solarize, to: &raster, canvas: document.size, selection: nil)
                case .desaturate:
                    try engine.applyAdjustment(.desaturate, to: &raster, canvas: document.size, selection: nil)
                case .boxBlur:
                    try engine.apply(.boxBlur(radius: 20), to: &raster, canvas: document.size, selection: nil)
                case .levels:
                    var levels = LevelsParams()
                    levels.rgb.gamma = 1.45
                    levels.rgb.inputBlack = 0.08
                    try engine.applyAdjustment(.levels(levels), to: &raster, canvas: document.size, selection: nil)
                default:
                    try engine.applyAdjustment(.invert, to: &raster, canvas: document.size, selection: nil)
                }
            }
            output = edited
        case .canvas:
            let size = IntSize(width: document.size.width + 200, height: document.size.height + 200)
            output = ImageOps.resizeCanvas(document, to: size, anchor: .center,
                                           fill: RGBA(r: 0.712, g: 0.278, b: 0.479))
            #expect(output.size == size)
        case .flatten, .mergeDown, .mergeVisible:
            let session = EditorSession(document: document, name: "Composite benchmark", app: AppModel())
            switch operation {
            case .flatten: session.flattenImage()
            case .mergeDown: session.selectLayer(document.layers[1].id); session.mergeDown()
            default: session.mergeVisible()
            }
            output = session.document
            let expectedLayers = operation == .mergeDown
                ? document.allLayers.count - (document.layers[1].children?.count ?? 0) - 1 : 1
            #expect(output.allLayers.count == expectedLayers)
        case .copyMerged:
            let session = EditorSession(document: document, name: "Composite benchmark", app: AppModel())
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            session.copy(merged: true, to: board)
            try #require(board.data(forType: .png) != nil)
            output = session.document
        case .contentAwareFill:
            let hole = IntRect(x: 2421, y: 1641, width: 100, height: 100)
            let session = EditorSession(document: document, name: "Content-Aware Fill benchmark", app: AppModel())
            session.selectLayer(try #require(document.layers.first?.id))
            let warm = IntRect(x: 1024, y: 1024, width: 45, height: 46)
            session.setSelection(Selection(rect: warm, canvas: document.size), name: "Warm selection")
            session.fillSelectionContentAware()
            session.endPendingToolEdits()
            session.setSelection(Selection(rect: hole, canvas: document.size), name: "Measured selection")
            let memory = FileFootprintSampler()
            let elapsed = Bench.time {
                session.fillSelectionContentAware()
                session.endPendingToolEdits()
            }
            report("content_aware_fill_ms", elapsed)
            report("content_aware_fill_peak_growth_mb", memory.finish())
            try #require(session.history.current.name == "Content-Aware Fill")
            output = session.document
        case .mask:
            let session = EditorSession(document: document, name: "Exact mask benchmark", app: AppModel())
            let id = try #require(document.layers.first?.id)
            session.selectLayer(id)
            session.addMask(id, .revealAll)
            session.paintTarget = .mask
            session.setActiveTool(.brush)
            session.options.paint.brush.diameter = 200
            session.app.foregroundColor = .black
            let start = ContinuousClock.now
            let samples = 120
            for i in 0...samples {
                let event = ToolEvent(location: CGPoint(x: 600 + 4800 * Double(i) / Double(samples), y: 2000),
                                      timestamp: Double(i) / 120)
                switch i {
                case 0: session.activeTool.mouseDown(event, session)
                case samples: session.activeTool.mouseUp(event, session)
                default: session.activeTool.mouseDragged(event, session)
                }
            }
            let drain = ContinuousClock.now
            session.endPendingToolEdits()
            report("mask_stroke_ms", Bench.seconds(since: start) * 1000)
            report("mask_drain_ms", Bench.seconds(since: drain) * 1000)
            try #require(session.document.layer(id)?.mask?.code(atDocument: IntPoint(x: 3000, y: 2000)) != UInt16.max)
            output = session.document
        }
        report("elapsed_ms", Bench.seconds(since: start) * 1000)
        report("resident_growth_mb", Bench.footprintMB() - before)
        report("process_peak_mb", Bench.peakFootprintMB())
        report("layers", output.allLayers.count)
        report("format", format.rawValue)
        withExtendedLifetime(output) {}
    }

    private func makeInkCompatible(_ layer: inout Layer, format: PixelFormat) {
        layer.style = nil
        layer.isClippingMask = false
        if layer.kind == .group {
            layer.blendMode = .passThrough
            layer.withChildren { children in
                for i in children.indices { makeInkCompatible(&children[i], format: format) }
            }
        } else {
            layer.blendMode = .normal
            layer.content = .pixels(layer.raster ?? RasterContent(format: format))
        }
    }

    private func report(_ metric: String, _ value: some CustomStringConvertible) {
        print("BENCH exact16_\(metric)=\(value)")
    }
}
