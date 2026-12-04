import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The Info panel describes one pixel of the document, in the document's own color mode. The panel is hosted
/// offscreen and read through its accessibility elements, so these tests see what a person would.
@MainActor
@Suite(.serialized) struct InfoPanelTests {
    // MARK: One source at the pointer

    /// Two flat layers: `lower` fills the canvas and `upper` covers its left half.
    struct Mode: CustomTestStringConvertible {
        var name: String
        var mode: ColorMode
        var format: PixelFormat
        var lower: Flat
        var upper: Flat
        var testDescription: String { name }
    }

    /// A layer color and what the panel must say about it.
    struct Flat {
        var color: RGBA
        var channels: [String: String]
        var lab: [String: String]
        var hex: String?
    }

    nonisolated private static let redLab = ["L": "54", "a": "81", "b": "70"]
    nonisolated private static let blueLab = ["L": "30", "a": "68", "b": "-112"]

    nonisolated private static func rgb(_ name: String, _ format: PixelFormat, one: String, zero: String) -> Mode {
        Mode(name: name, mode: .rgb, format: format,
             lower: Flat(color: RGBA(r: 1, g: 0, b: 0), channels: ["R": one, "G": zero, "B": zero], lab: redLab, hex: "#FF0000"),
             upper: Flat(color: RGBA(r: 0, g: 0, b: 1), channels: ["R": zero, "G": zero, "B": one], lab: blueLab, hex: "#0000FF"))
    }

    nonisolated private static func neutral(_ name: String, _ mode: ColorMode, _ format: PixelFormat, label: String,
                                            lower: (Float, String), upper: (Float, String)) -> Mode {
        Mode(name: name, mode: mode, format: format,
             lower: Flat(color: RGBA(white: lower.0), channels: [label: lower.1], lab: [:]),
             upper: Flat(color: RGBA(white: upper.0), channels: [label: upper.1], lab: [:]))
    }

    nonisolated static let modes: [Mode] = [
        rgb("RGB 8", .rgba8, one: "255", zero: "0"),
        rgb("RGB 16 half float", .rgba16f, one: "255", zero: "0"),
        rgb("RGB 16", .rgba16u, one: "65535", zero: "0"),
        rgb("RGB 32", .rgba32f, one: "1.0000", zero: "0.0000"),
        neutral("Grayscale 8", .grayscale, .rgba8, label: "K", lower: (0.25, "75%"), upper: (0.75, "25%")),
        neutral("Grayscale 16", .grayscale, .rgba16u, label: "Gray", lower: (0.25, "16384"), upper: (0.75, "49151")),
        neutral("Grayscale 32", .grayscale, .rgba32f, label: "K", lower: (0.25, "75%"), upper: (0.75, "25%")),
        neutral("Bitmap", .bitmap, .rgba8, label: "K", lower: (0, "100%"), upper: (1, "0%")),
        Mode(name: "Lab 8", mode: .lab, format: .rgba8, lower: Flat(color: RGBA(r: 1, g: 0, b: 0), channels: redLab, lab: redLab),
             upper: Flat(color: RGBA(r: 0, g: 0, b: 1), channels: blueLab, lab: blueLab)),
        Mode(name: "Lab 16", mode: .lab, format: .rgba16u, lower: Flat(color: RGBA(r: 1, g: 0, b: 0), channels: redLab, lab: redLab),
             upper: Flat(color: RGBA(r: 0, g: 0, b: 1), channels: blueLab, lab: blueLab)),
    ]

    private static func session(_ mode: Mode) -> EditorSession {
        let size = IntSize(width: 64, height: 48)
        let gray = mode.mode == .grayscale && mode.format != .rgba32f
        var doc = Document(size: size, workingProfile: gray ? .genericGray() : .sRGB, pixelFormat: mode.format,
                           background: mode.lower.color)
        doc.colorMode = mode.mode
        var upper = Layer.pixels("Upper", format: mode.format)
        upper.withPixels {
            $0.surface.fill(premultiplied: mode.upper.color.premultiplied, in: IntRect(x: 0, y: 0, width: 32, height: 48))
        }
        doc.layers.append(upper)
        return session(doc)
    }

    private static func session(_ doc: ChromaCore.Document) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        return EditorSession(document: doc, name: "Info", app: app)
    }

    /// Every row at the pointer describes the same color: the merged image with Sample All Layers on, and the
    /// active layer with it off.
    @Test(arguments: modes)
    func pointerRowsDescribeOnePixel(_ mode: Mode) async {
        let s = Self.session(mode)
        s.pointerLocation = CGPoint(x: 10.5, y: 10.5)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        for active in 0...1 {
            s.selectLayer(s.document.layers[active].id)
            for merged in [true, false] {
                s.options.paint.eyedropperSampleAllLayers = merged
                let expected = merged || active == 1 ? mode.upper : mode.lower
                let rows = expected.channels.merging(expected.lab) { $1 }.merging(["X": "10 px", "Y": "10 px"]) { $1 }
                func shown() -> [String: String] {
                    Dictionary(uniqueKeysWithValues: rows.keys.compactMap { key in panel.value(key).map { (key, $0) } })
                }
                await panel.settle { shown() == rows && panel.hex == expected.hex }
                #expect(shown() == rows, "layer \(active) active, Sample All Layers \(merged ? "on" : "off")")
                #expect(panel.hex == expected.hex, "layer \(active) active, Sample All Layers \(merged ? "on" : "off")")
                if mode.mode == .bitmap { #expect(panel.value("L") == nil) }
                if mode.mode != .rgb { #expect(panel.value("R") == nil, "R belongs to RGB documents: \(panel.rows)") }
            }
        }
    }

    /// The pointer reads the pixel it is over, not a reduced preview of the area around it.
    @Test(arguments: [PixelFormat.rgba8, .rgba32f])
    func pointerReadsFullResolution(_ format: PixelFormat) async {
        var doc = Document(size: IntSize(width: 2048, height: 64), pixelFormat: format, background: .black)
        let id = doc.layers[0].id
        doc.updateLayer(id) { layer in
            layer.withPixels {
                $0.surface.fill(premultiplied: RGBA.white.premultiplied, in: IntRect(x: 1001, y: 0, width: 1, height: 64))
            }
        }
        let s = Self.session(doc)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        for (x, code) in [(1000, 0.0), (1001, 255.0), (1002, 0.0)] {
            s.pointerLocation = CGPoint(x: Double(x) + 0.5, y: 5.5)
            let value = format == .rgba8 ? "\(Int(code))" : String(format: "%.4f", code / 255)
            await panel.settle { panel.value("X") == "\(x) px" && panel.value("R") == value }
            #expect(panel.value("R") == value, "pixel \(x)")
            #expect(panel.value("L") == (code == 0 ? "0" : "100"), "pixel \(x)")
        }
    }

    /// A translucent layer reads as its own color and opacity, and the merged image as the mix.
    @Test func pointerReadsOpacityFromTheSameSample() async {
        var doc = Document(size: IntSize(width: 16, height: 16))
        var layer = Layer.pixels("Half", format: .rgba8)
        layer.withPixels {
            $0.surface.fill(premultiplied: RGBA(r: 1, g: 0, b: 0, a: 128 / 255).premultiplied, in: IntRect(x: 0, y: 0, width: 16, height: 16))
        }
        doc.layers = [layer]
        doc.setActiveLayer(layer.id)
        let s = Self.session(doc)
        s.pointerLocation = CGPoint(x: 4.5, y: 4.5)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        for merged in [true, false] {
            s.options.paint.eyedropperSampleAllLayers = merged
            await panel.settle { panel.value("Opacity") == "50%" }
            #expect(panel.value("R") == "255" && panel.value("G") == "0" && panel.value("Opacity") == "50%", "\(panel.rows)")
        }
    }

    // MARK: Native inks

    private static func inkSession(_ format: CMYKFormat) throws -> EditorSession {
        let m = format.maximum
        func code(_ percent: Double) -> UInt16 { UInt16((Double(m) * percent / 100).rounded()) }
        let lower = CMYKSample(ink: SIMD4(code(100), code(20), 0, 0), alpha: m)
        let upper = CMYKSample(ink: SIMD4(0, code(60), code(80), code(40)), alpha: m)
        var doc = Document(size: IntSize(width: 64, height: 48), inkFormat: format, profile: try .generic(), background: lower)
        var layer = Layer(name: "Upper", content: .inks(CMYKRaster(format: format)))
        layer.withInks { $0.edit(IntRect(x: 0, y: 0, width: 32, height: 48)) { _, _ in upper } }
        doc.layers.append(layer)
        return session(doc)
    }

    /// CMYK documents show their own ink percentages, and no RGB numbers or hex.
    @Test(arguments: CMYKFormat.allCases)
    func cmykPointerShowsInks(_ format: CMYKFormat) async throws {
        let s = try Self.inkSession(format)
        s.pointerLocation = CGPoint(x: 10.5, y: 10.5)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        let lower = ["C": "100%", "M": "20%", "Y": "0%", "K": "0%"], upper = ["C": "0%", "M": "60%", "Y": "80%", "K": "40%"]
        for active in 0...1 {
            s.selectLayer(s.document.layers[active].id)
            for merged in [true, false] {
                s.options.paint.eyedropperSampleAllLayers = merged
                let expected = merged || active == 1 ? upper : lower
                await panel.settle { expected.allSatisfy { panel.ink($0.key) == $0.value } }
                for (label, value) in expected {
                    #expect(panel.ink(label) == value, "layer \(active) active, merged \(merged): \(panel.rows)")
                }
                #expect(panel.value("R") == nil && panel.value("G") == nil && panel.value("B") == nil)
                #expect(panel.hex == nil)
                #expect(panel.value("L") != nil)
            }
        }
    }

    /// The chip beside the inks is their color on the press, at the pointer and beside each Color Sampler.
    @Test(arguments: CMYKFormat.allCases)
    func cmykSwatchShowsTheInkColor(_ format: CMYKFormat) async throws {
        let s = try Self.inkSession(format)
        let profile = try #require(s.document.cmykProfile)
        let m = format.maximum
        let upper = s.document.mergedInks(at: IntPoint(x: 10, y: 10)).quantized(to: format)
        #expect(upper.ink.w == UInt16((Double(m) * 0.4).rounded()))
        let expected = try InkPreviewTransforms.for(profile).preview([upper], format: format)[0]

        let sampler = ColorSampler(at: CGPoint(x: 10.5, y: 10.5))
        s.document.colorSamplers = [sampler]
        s.commit("Color Sampler")
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        await panel.settle { panel.rows.contains { $0.contains("#1") && $0.contains("60%") } }
        let reading = try #require(ColorSamplerReadings.for(s).readings[sampler.id])
        let swatch = try #require(reading.swatch, "a CMYK Color Sampler has no swatch")
        for i in 0..<4 { #expect(abs(swatch.simd[i] - expected.simd[i]) < 0.01) }
        // One chip with the pointer away, and one more with it over the image.
        let one = panel.pixels(of: expected)
        #expect(one > 100, "the sampler's chip is not drawn")
        s.pointerLocation = CGPoint(x: 10.5, y: 10.5)
        await panel.settle { panel.ink("M") == "60%" && panel.pixels(of: expected) > one }
        #expect(panel.pixels(of: expected) > one + 100, "the pointer's chip is not drawn")
    }

    // MARK: Document facts

    @Test func cmykProfileIsTheOneTheStatusBarShows() throws {
        let s = try Self.inkSession(.cmyk8)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        let name = s.layerRows.document.profile.label
        #expect(name.contains("CMYK"))
        #expect(panel.value("Profile") == name, "\(panel.rows)")
    }

    /// Print size follows the ruler unit. Pixels and percent say nothing about print, so the resolution unit
    /// decides: inches for pixels per inch, centimeters for pixels per centimeter.
    @Test func printSizeFollowsTheRulerUnit() async {
        let doc = Document(size: IntSize(width: 750, height: 1200), resolution: 300)
        let s = Self.session(doc)
        let prefs = CanvasPreferences(defaults: TestDefaults.make("info"))
        let panel = HostedInfoPanel(s, preferences: prefs)
        defer { panel.close() }
        let cases: [(LengthUnit, ResolutionUnit, Double, Double, String)] = [
            (.inches, .pixelsPerInch, 2.5, 4, "in"), (.centimeters, .pixelsPerInch, 6.35, 10.16, "cm"),
            (.millimeters, .pixelsPerInch, 63.5, 101.6, "mm"), (.points, .pixelsPerInch, 180, 288, "pt"),
            (.picas, .pixelsPerInch, 15, 24, "pc"), (.inches, .pixelsPerCentimeter, 2.5, 4, "in"),
            (.pixels, .pixelsPerInch, 2.5, 4, "in"), (.percent, .pixelsPerInch, 2.5, 4, "in"),
            (.pixels, .pixelsPerCentimeter, 6.35, 10.16, "cm"), (.percent, .pixelsPerCentimeter, 6.35, 10.16, "cm"),
        ]
        for (ruler, resolution, width, height, suffix) in cases {
            prefs.rulerUnit = ruler
            prefs.resolutionUnit = resolution
            func shown() -> [String] { (panel.value("Print size") ?? "").split(separator: " ").map(String.init) }
            let density = resolution == .pixelsPerCentimeter ? "118.11 px/cm" : "300 ppi"
            await panel.settle {
                shown().last == suffix && shown().first.flatMap(Double.init) == width && panel.value("Resolution") == density
            }
            let text = shown()
            #expect(text.count == 4 && text.last == suffix, "\(ruler), \(resolution): \(text)")
            #expect(text.first.flatMap(Double.init) == width, "\(ruler), \(resolution): \(text)")
            #expect(text.count > 2 && Double(text[2]) == height, "\(ruler), \(resolution): \(text)")
            #expect(panel.value("Resolution") == density, "\(ruler), \(resolution)")
        }
    }

    // MARK: Layout

    /// Ten samplers in a short panel: the rest scrolls into view.
    @Test func panelScrolls() async throws {
        let s = Self.session(Document(size: IntSize(width: 64, height: 48), background: .white))
        s.document.colorSamplers = (0..<10).map { ColorSampler(at: CGPoint(x: Double($0) * 5 + 0.5, y: 10.5)) }
        s.commit("Color Samplers")
        let panel = HostedInfoPanel(s, size: CGSize(width: 253, height: 240))
        defer { panel.close() }
        await panel.settle { panel.rows.contains { $0.contains("#10") } && panel.scroll != nil }
        let scroll = try #require(panel.scroll, "the panel has no scroll view")
        let content = try #require(scroll.documentView)
        #expect(scroll.hasVerticalScroller || scroll.contentView.bounds.height <= 240)
        #expect(content.frame.height > scroll.contentView.bounds.height + 100, "the content is not taller than the panel")
        #expect(content.frame.width <= scroll.contentView.bounds.width + 0.5, "the panel scrolls sideways")
    }

    /// Red going from one digit to three moves neither the green and blue beside it nor any row below.
    @Test func rowsKeepTheirPlaceAsDigitsChange() async {
        var doc = Document(size: IntSize(width: 64, height: 48), background: RGBA(r: 1, g: 0, b: 0))
        let id = doc.layers[0].id
        doc.updateLayer(id) { layer in
            layer.withPixels {
                $0.surface.fill(premultiplied: RGBA.black.premultiplied, in: IntRect(x: 0, y: 0, width: 32, height: 48))
            }
        }
        let s = Self.session(doc)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        s.pointerLocation = CGPoint(x: 10.5, y: 10.5)
        await panel.settle { panel.value("R") == "0" }
        let narrow = panel.strip(76..<200)
        s.pointerLocation = CGPoint(x: 40.5, y: 10.5)
        await panel.settle { panel.value("R") == "255" }
        #expect(panel.value("R") == "255" && panel.value("G") == "0")
        let same = narrow == panel.strip(76..<200)
        #expect(same, "the rows moved")
        #expect(Set(narrow).count > 2, "the strip shows the green and blue values")
    }

    // MARK: Sample All Layers

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .bitmap, .cmyk])
    func colorSamplerOffersSampleAllLayersInEveryMode(_ mode: ColorMode) async throws {
        let s = try mode == .cmyk ? Self.inkSession(.cmyk8) : Self.session(#require(Self.modes.first { $0.mode == mode }))
        s.setActiveTool(.colorSampler)
        let bar = HostedInfoPanel(s, size: CGSize(width: 1200, height: OptionMetrics.barHeight)) { OptionsBar() }
        defer { bar.close() }
        await bar.settle { bar.rows.contains { $0.contains("Clear All") } }
        #expect(bar.rows.contains { $0.contains("Sample All Layers") }, "\(bar.rows)")
    }

    /// Samplers keep reading the merged image until the setting is turned off, then read the active layer.
    @Test func samplersFollowSampleAllLayersInEveryMode() async throws {
        for mode in Self.modes {
            let s = Self.session(mode)
            try await samplers(s, name: mode.name, lower: mode.lower.channels, upper: mode.upper.channels)
        }
        for format in CMYKFormat.allCases {
            try await samplers(Self.inkSession(format), name: "\(format)", lower: ["C": "100%", "M": "20%", "Y": "0%", "K": "0%"],
                               upper: ["C": "0%", "M": "60%", "Y": "80%", "K": "40%"])
        }
    }

    private func samplers(_ s: EditorSession, name: String, lower: [String: String], upper: [String: String]) async throws {
        let sampler = ColorSampler(at: CGPoint(x: 10.5, y: 10.5))
        s.document.colorSamplers = [sampler]
        s.commit("Color Sampler")
        s.showExtras = false   // The canvas hides the marks. The Info panel still reads the samples.
        s.selectLayer(s.document.layers[0].id)
        let model = ColorSamplerReadings.for(s)
        #expect(s.options.paint.eyedropperSampleAllLayers, "Sample All Layers starts on")
        for (merged, expected) in [(true, upper), (false, lower), (true, upper)] {
            s.options.paint.eyedropperSampleAllLayers = merged
            model.refresh(s)
            await model.settle()
            let reading = try #require(model.readings[sampler.id], "\(name)")
            let channels = Dictionary(uniqueKeysWithValues: reading.channels.map { ($0.label, $0.value) }).filter { $0.key != "A" }
            #expect(channels == expected, "\(name), Sample All Layers \(merged ? "on" : "off")")
        }
    }

    // MARK: No pixels to read

    /// An adjustment layer has no pixels of its own, so the panel says so and shows no color in their place.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func aLayerWithoutPixelsSaysSo(_ format: PixelFormat) async throws {
        var doc = Document(size: IntSize(width: 64, height: 48), pixelFormat: format, background: RGBA(r: 1, g: 0, b: 0))
        let adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        doc.layers.append(adjustment)
        doc.setActiveLayer(adjustment.id)
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 10.5, y: 10.5))]
        let s = Self.session(doc)
        s.options.paint.eyedropperSampleAllLayers = false
        s.pointerLocation = CGPoint(x: 10.5, y: 10.5)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        func notes() -> Int { panel.rows.count { $0 == "The active layer has no pixels to sample." } }
        await panel.settle { notes() == 2 }
        #expect(notes() == 2, "once at the pointer and once for the samplers: \(panel.rows)")
        #expect(panel.value("X") == "10 px")
        #expect(panel.value("R") == nil && panel.value("L") == nil && panel.hex == nil)
        #expect(ColorSamplerReadings.for(s).readings.isEmpty)

        s.options.paint.eyedropperSampleAllLayers = true
        await panel.settle { notes() == 0 && panel.value("R") != nil }
        #expect(notes() == 0)
        #expect(panel.value("G") == (format == .rgba8 ? "255" : format == .rgba16u ? "65535" : "1.0000"), "\(panel.rows)")
    }

    // MARK: Newest pointer position

    /// The first position needs a slow merged read through many blurred layers, and the second only a word of the
    /// active layer. Whatever order the reads finish in, the panel ends on the second and never goes back.
    @Test func aNewerPositionBeatsASlowerOlderRead() async {
        var doc = Document(size: IntSize(width: 3000, height: 2000), background: RGBA(r: 1, g: 0, b: 0))
        for i in 0..<12 {
            var layer = Layer.pixels("Glow \(i)", format: .rgba8)
            layer.withPixels {
                $0.surface.fill(premultiplied: RGBA(r: 0, g: 0, b: 1).premultiplied, in: IntRect(x: 0, y: 0, width: 1500, height: 2000))
            }
            var style = LayerStyle()
            var shadow = DropShadowEffect()
            shadow.size = 100
            style.dropShadow = shadow
            layer.style = style
            doc.layers.append(layer)
        }
        let s = Self.session(doc)
        s.selectLayer(s.document.layers[0].id)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        for round in 0..<3 {
            s.options.paint.eyedropperSampleAllLayers = true
            s.pointerLocation = CGPoint(x: 700.5 + Double(round), y: 500.5)
            await panel.turn()
            s.options.paint.eyedropperSampleAllLayers = false
            s.pointerLocation = CGPoint(x: 2500.5, y: 1500.5)
            await panel.settle { panel.value("X") == "2500 px" && panel.value("R") == "255" }
            #expect(panel.value("X") == "2500 px" && panel.value("R") == "255" && panel.value("B") == "0")
            for _ in 0..<40 {
                await panel.turn()
                #expect(panel.value("X") == "2500 px" && panel.value("B") == "0", "an older read replaced a newer one")
            }
        }
    }

    /// Each pixel's red value is its own X, so a row from another position than X is visible at once.
    @Test func positionAndColorStayTogetherWhileMoving() async {
        var doc = Document(size: IntSize(width: 256, height: 8), background: .black)
        let id = doc.layers[0].id
        doc.updateLayer(id) { layer in
            layer.withPixels { raster in
                for x in 0..<256 {
                    raster.surface.fill(premultiplied: RGBA(r: Float(x) / 255, g: 0, b: 0).premultiplied, in: IntRect(x: x, y: 0, width: 1, height: 8))
                }
            }
        }
        let s = Self.session(doc)
        let panel = HostedInfoPanel(s)
        defer { panel.close() }
        for x in stride(from: 3, through: 253, by: 5) {
            s.pointerLocation = CGPoint(x: Double(x) + 0.5, y: 3.5)
            await panel.turn()
            if let red = panel.value("R") { #expect(panel.value("X") == "\(red) px") }
        }
        await panel.settle { panel.value("R") == "253" }
        #expect(panel.value("X") == "253 px" && panel.value("R") == "253")
        s.pointerLocation = nil
        await panel.settle { panel.value("X") == nil }
        #expect(panel.value("X") == nil && panel.value("R") == nil)
        #expect(panel.rows.contains("Move the pointer over the image."))
    }
}

/// A panel in an offscreen window, read through accessibility. SwiftUI builds its accessibility elements only once an
/// assistive app asks for them, which `assistive` stands in for while the panel is open.
@MainActor
final class HostedInfoPanel {
    private let window: NSWindow
    let host: NSView

    convenience init(_ session: EditorSession, size: CGSize = CGSize(width: 300, height: 700),
                     preferences: CanvasPreferences? = nil) {
        self.init(session, size: size, preferences: preferences) { InfoPanel() }
    }

    init(_ session: EditorSession, size: CGSize, preferences: CanvasPreferences? = nil, @ViewBuilder _ content: () -> some View) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: content().environment(session).environment(session.app)
            .environment(preferences ?? CanvasPreferences(defaults: TestDefaults.make("info-panel")))
            .frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFrontRegardless()
        AssistiveClient.begin(self)
        for _ in 0..<50 where rows.isEmpty { layout() }
    }

    func close() {
        AssistiveClient.end(self)
        window.close()
    }

    private func layout() {
        read = nil
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        host.layoutSubtreeIfNeeded()
    }

    /// One pass of the main actor, so finished reads land, and then of layout.
    func turn() async {
        layout()
        try? await Task.sleep(for: .milliseconds(5))
        layout()
    }

    /// Runs until `done`. The whole suite running at once can hold the main actor for longer than any fixed wait, so it
    /// also takes turns enough for the panel to draw and its reads to land. After a wait that runs out, the rest are
    /// short and a broken panel still fails soon.
    func settle(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + patience
        var turns = 0
        while !done() {
            guard turns < leastTurns || ContinuousClock.now < deadline else {
                (patience, leastTurns) = (.seconds(1), 20)
                return
            }
            turns += 1
            await turn()
        }
    }
    private var leastTurns = 400
    private var patience = Duration.seconds(90)

    private var elements: [NSObject] {
        var found: [NSObject] = [], seen: Set<ObjectIdentifier> = []
        func visit(_ element: Any) {
            guard let element = element as? NSObject, seen.insert(ObjectIdentifier(element)).inserted else { return }
            found.append(element)
            (Self.attribute(element, "accessibilityChildren") as? [Any])?.forEach(visit)
        }
        visit(host)
        return found
    }

    private static func attribute(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    /// A row of a label and its value is one element: "Profile, sRGB IEC61966-2.1".
    private static func text(_ element: NSObject) -> String? {
        func string(_ name: String) -> String? { (attribute(element, name) as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let parts = [string("accessibilityLabel") ?? string("accessibilityTitle"), string("accessibilityValue")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// What each element says, in reading order. Read once per layout pass.
    var rows: [String] {
        if let read { return read }
        let rows = elements.compactMap(Self.text)
        read = rows
        return rows
    }
    private var read: [String]?

    /// The value beside a label, as "Profile, sRGB", or within a row of channels, as "R 255  G 0  B 0". Color Sampler
    /// rows start with their number and are left out.
    func value(_ label: String) -> String? { value(label, in: rows.filter { !$0.hasPrefix("#") }) }

    /// An ink percentage, which "Y" could otherwise confuse with the pointer's Y.
    func ink(_ label: String) -> String? { value(label, in: rows.filter { !$0.hasPrefix("#") && $0.contains("%") }) }

    private func value(_ label: String, in rows: [String]) -> String? {
        for row in rows {
            if row.hasPrefix(label + ", ") { return String(row.dropFirst(label.count + 2)) }
            let words = row.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
            guard let i = words.firstIndex(of: label), i + 1 < words.count, words[i + 1].first?.isNumber == true || words[i + 1].hasPrefix("-"),
                  words.count >= 4 || words.first == label else { continue }
            return words[i + 1]
        }
        return nil
    }

    /// The hex color at the pointer.
    var hex: String? {
        for row in rows where !row.contains("#1 ") && !row.contains("#1,") {
            for word in row.split(whereSeparator: { $0 == " " || $0 == "," }) where word.hasPrefix("#") && word.count == 7 {
                return String(word)
            }
        }
        return nil
    }

    var scroll: NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return find(host)
    }

    func bitmap(_ appearance: NSAppearance.Name = .aqua) -> NSBitmapImageRep? {
        window.appearance = NSAppearance(named: appearance)
        layout()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// The drawn pixels between two distances from the panel's left edge, as sRGB bytes.
    func strip(_ columns: Range<Int>) -> [UInt32] {
        let (pixels, width) = pixels()
        let scale = width / Int(host.bounds.width)
        return pixels.enumerated().filter { columns.contains($0.offset % width / scale) }.map(\.element)
    }

    /// How many drawn pixels have this sRGB color.
    func pixels(of color: RGBA) -> Int {
        let want = [color.r, color.g, color.b].map { Int(($0 * 255).rounded()) }
        return pixels().0.count { pixel in
            (0..<3).allSatisfy { abs(Int(pixel >> (8 * UInt32($0)) & 255) - want[$0]) <= 5 }
        }
    }

    private func pixels() -> ([UInt32], width: Int) {
        guard let image = bitmap()?.cgImage else { return ([], 1) }
        var pixels = [UInt32](repeating: 0, count: image.width * image.height)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: ColorProfile.sRGB.cgColorSpace,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return (pixels, image.width)
    }
}
