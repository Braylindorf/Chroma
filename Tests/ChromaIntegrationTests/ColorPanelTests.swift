import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import PrismColorApple
import PrismColorCore
import SwiftUI
import Testing

/// The numbers behind the Color panel's sliders, its preferences and its recent colors.
@MainActor
@Suite(.serialized) struct ColorPanelTests {
    /// The documents whose numbers differ in meaning.
    enum Kind: String, CaseIterable, Sendable {
        case srgb8, p316, p332, gray8, gray16, gray32, lab8, lab16, cmyk8, cmyk16
        var mode: ColorMode {
            switch self {
            case .srgb8, .p316, .p332: .rgb
            case .gray8, .gray16, .gray32: .grayscale
            case .lab8, .lab16: .lab
            case .cmyk8, .cmyk16: .cmyk
            }
        }
        var depth: BitDepth {
            if rawValue.hasSuffix("32") { return .thirtyTwo }
            return rawValue.hasSuffix("16") ? .sixteen : .eight
        }
        var profile: WorkingColorProfile {
            switch self {
            case .p316, .p332: .displayP3
            case .gray8, .gray16: .genericGray()
            case .lab8, .lab16: .adobeRGB
            default: .sRGB
            }
        }
    }

    private static let press = "included.fogra39"

    private func app(cmyk: String = Self.press) -> AppModel {
        let app = AppModel()
        app.openWindow = nil
        let settings = ColorSettings(defaults: TestDefaults.make("color-panel"))
        settings.setProfileID(cmyk, for: .cmyk)
        app.profileLibrary = ProfileLibrary(settings: settings, files: [])
        return app
    }

    private func session(_ kind: Kind, app: AppModel? = nil) throws -> EditorSession {
        let app = app ?? self.app()
        let spec = NewDocumentSpec(name: "Color", size: IntSize(width: 32, height: 32), resolution: 72, workingProfile: kind.profile,
                                   background: .white, colorMode: kind.mode, bitDepth: kind.depth, pixelAspectRatio: .square)
        let s = kind.mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        #expect(s.document.colorMode == kind.mode && s.document.bitDepth == kind.depth)
        return s
    }

    private func host(_ s: EditorSession, _ mode: ColorPanelMode, _ size: CGSize = CGSize(width: 322, height: 260)) -> HostedPanel {
        s.app.colorPanel.mode = mode
        return HostedPanel(ColorPanel().environment(s).environment(s.app), size: size)
    }

    private func expectClose(_ a: [Double], _ b: [Double], _ tolerance: Double, _ label: String) {
        #expect(a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }, "\(label): \(a) expected \(b)")
    }

    // MARK: Conversions

    /// A muted color every one of these documents can hold.
    private static let sample = RGBA(r: 0.62, g: 0.45, b: 0.36)

    @Test(arguments: Kind.allCases) func numbersAreTheDocumentsOwn(_ kind: Kind) throws {
        let s = try session(kind), models = s.colorModels, settings = s.app.colorSettings
        guard kind.mode != .cmyk else { return try inkNumbers(kind, s) }
        s.app.foregroundColor = Self.sample
        let swatch = s.paintSwatch(.foreground), c = Self.sample
        #expect(swatch == .color(c))
        expectClose(try models.numbers(of: swatch, in: .rgb), [c.r, c.g, c.b].map { Double($0) * 255 }, 0, "RGB")
        let hsb = HSBA(c)
        expectClose(try models.numbers(of: swatch, in: .hsb), [hsb.h, hsb.s * 100, hsb.b * 100], 0, "HSB")

        // Managed Grayscale swatches are sRGB until they are painted; other documents' are in the working profile.
        let managed = kind == .gray8 || kind == .gray16
        let source = managed ? WorkingColorProfile.sRGB : s.document.colorProfile.rgbRepresentation
        let rgb = [c.r, c.g, c.b]
        let painted = s.document.constrainInterfaceColor(c)
        let code: Float = if kind.mode == .grayscale { painted.r } else {
            try InkColorTransform(source: source.apple, destination: #require(s.app.profileLibrary.optionNow(settings.profileID(for: .gray))?.working).apple,
                                  settings: settings.conversion).convert(rgb)[0]
        }
        expectClose(try models.numbers(of: swatch, in: .grayscale), [(1 - Double(code)) * 100], 1e-4, "K")
        let target = try #require(s.app.profileLibrary.optionNow(Self.press)?.ink)
        let inks = try InkColorTransform(source: source.apple, destination: target.appleProfile, settings: settings.conversion).convert(rgb)
        expectClose(try models.numbers(of: swatch, in: .cmyk), inks.map { Double(clamp($0, 0, 1)) * 100 }, 1e-4, "CMYK")

        let lab = try LabConversion(profile: s.document.colorProfile.apple, direction: .deviceToLab,
                                    options: .init(intent: .relativeColorimetric, blackPoint: .off, policy: .chroma))
            .convert(SIMD4(Double(painted.r), managed ? 0 : Double(painted.g), managed ? 0 : Double(painted.b), 0))
        expectClose(try models.numbers(of: swatch, in: .lab), [lab.x, lab.y, lab.z], 1e-6, "Lab")
    }

    private func inkNumbers(_ kind: Kind, _ s: EditorSession) throws {
        let format = try #require(s.document.inkFormat), profile = try #require(s.document.cmykProfile)
        let scale: UInt16 = format == .cmyk16 ? 257 : 1
        let recipe = CMYKSample(ink: SIMD4(40, 110, 120, 30) &* scale, alpha: format.maximum)
        s.setInk(recipe, target: .foreground)
        let swatch = s.paintSwatch(.foreground), models = s.colorModels
        #expect(swatch == .ink(recipe))
        let inks = (0..<4).map { Double(recipe.ink[$0]) / Double(format.maximum) }
        expectClose(try models.numbers(of: swatch, in: .cmyk), inks.map { $0 * 100 }, 1e-9, "CMYK")
        let preview = try InkPreviewTransforms.for(profile).preview([recipe], format: format)[0]
        expectClose(try models.numbers(of: swatch, in: .rgb), [preview.r, preview.g, preview.b].map { Double($0) * 255 }, 0, "RGB")
        let lab = try LabConversion(profile: profile.appleProfile, direction: .deviceToLab,
                                    options: .init(intent: .relativeColorimetric, blackPoint: .off, policy: .chroma))
            .convert(SIMD4(inks[0], inks[1], inks[2], inks[3]))
        expectClose(try models.numbers(of: swatch, in: .lab), [lab.x, lab.y, lab.z], 1e-9, "Lab")
    }

    /// Numbers in every model become a swatch that reads back as those numbers.
    @Test(arguments: Kind.allCases) func numbersRoundTripThroughTheSwatch(_ kind: Kind) throws {
        let s = try session(kind), models = s.colorModels
        let neutral = kind.mode == .grayscale
        let cases: [(ColorPanelMode, [Double], Double)] = [
            (.rgb, [140, 120, 100], kind.mode == .cmyk ? 4 : 1e-4), (.hsb, [30, 25, 60], kind.mode == .cmyk ? 4 : 1e-3),
            (.grayscale, [37.5], kind.mode == .cmyk ? 1.5 : 0.1),
            // An ink document's recipe is the numbers; elsewhere another recipe can give the same color.
            (.cmyk, [12, 34, 45, 10], 0.2), (.lab, [55, neutral ? 0 : 8, neutral ? 0 : 12], kind.mode == .cmyk ? 1.5 : 0.05),
        ]
        for (mode, numbers, tolerance) in cases where mode != .cmyk || kind.mode == .cmyk {
            let swatch = try models.replacing(s.paintSwatch(.foreground), with: numbers, in: mode)
            expectClose(try models.numbers(of: swatch, in: mode), numbers, tolerance, "\(kind) \(mode)")
            #expect(!models.clips(lab: try models.numbers(of: swatch, in: .lab), to: swatch), "\(kind) \(mode)")
        }
    }

    /// White is bare paper and black is black, whichever way they are asked for.
    @Test(arguments: Kind.allCases) func whiteAndBlackAreExact(_ kind: Kind) throws {
        let s = try session(kind), models = s.colorModels
        for mode in ColorPanelMode.allCases {
            let white: [Double] = switch mode {
            case .square, .hsb: [0, 0, 100]
            case .rgb: [255, 255, 255]
            case .grayscale: [0]
            case .cmyk: [0, 0, 0, 0]
            case .lab: [100, 0, 0]
            }
            let swatch = try models.replacing(s.paintSwatch(.foreground), with: white, in: mode)
            switch swatch {
            case .ink(let sample): #expect(sample.ink == .zero && sample.alpha == s.document.inkFormat?.maximum, "\(kind) \(mode): \(sample)")
            case .color(let c): #expect(c.hex == "FFFFFF" && c.a == 1, "\(kind) \(mode): \(c)")
            }
        }
    }

    @Test func labOutsideTheDocumentIsClippedAndSaysSo() throws {
        let note = "Clipped to this document’s colors."
        let s = try session(.srgb8)
        s.app.foregroundColor = RGBA(r: 0.5, g: 0.5, b: 0.5)
        let panel = host(s, .lab)
        defer { panel.close() }
        #expect(!panel.shows(note))
        #expect(panel.type("-120", into: "a"))
        #expect(panel.wait { panel.shows(note) })
        let c = s.app.foregroundColor
        #expect([c.r, c.g, c.b].allSatisfy { (0...1).contains($0) })
        // The typed number stays, so the way back leads through the same colors.
        #expect(panel.field("a")?.value.hasPrefix("-120") == true)
        #expect(panel.type("0", into: "a"))
        #expect(panel.wait { !panel.shows(note) })
        let back = s.app.foregroundColor.bytes
        #expect([back.r, back.g, back.b].allSatisfy { abs($0 - 128) <= 1 }, "\(back)")
    }

    // MARK: The sliders

    /// Stepping any channel up and down moves nothing else and comes back to the same color.
    @Test(arguments: [Kind.srgb8, .p332, .gray16, .gray32, .lab16, .cmyk8, .cmyk16]) func steppingOneNumberLeavesTheOthers(_ kind: Kind) throws {
        let s = try session(kind)
        for mode in ColorPanelMode.allCases where mode != .square {
            if let format = s.document.inkFormat {
                let scale: UInt16 = format == .cmyk16 ? 257 : 1
                s.setInk(CMYKSample(ink: SIMD4(41, 111, 121, 31) &* scale, alpha: format.maximum), target: .foreground)
            } else {
                s.app.foregroundColor = Self.sample
            }
            let panel = host(s, mode)
            defer { panel.close() }
            let sliders = try mode.channels.map { try #require(panel.slider($0.name)) }
            let fields = try mode.channels.map { try #require(panel.field($0.name)) }
            func values() -> [String] { fields.map(panel.value(of:)) }
            // The first steps settle the color on the numbers shown; from there every step is reversible. Black can
            // start within a step of 0, where stepping down stops.
            for slider in sliders { #expect(panel.step(slider, up: true) && panel.step(slider, up: true) && panel.step(slider, up: false)) }
            let start = values(), swatch = s.paintSwatch(.foreground)
            for i in sliders.indices {
                for up in [true, false, false, true] {
                    #expect(panel.step(sliders[i], up: up))
                    var others = values(), expected = start
                    others.remove(at: i)
                    expected.remove(at: i)
                    #expect(others == expected, "\(kind) \(mode) \(mode.channels[i].name)")
                }
                #expect(panel.wait { values() == start }, "\(kind) \(mode) \(mode.channels[i].name): \(values()) from \(start)")
                #expect(s.paintSwatch(.foreground) == swatch, "\(kind) \(mode) \(mode.channels[i].name)")
            }
        }
    }

    @Test func slidersChangeTheChipBeingEdited() throws {
        let s = try session(.srgb8)
        s.app.foregroundColor = RGBA(r: 0.25, g: 0.3, b: 0.35)
        s.app.backgroundColor = RGBA(hex: "406080", fallback: .white)
        let front = s.app.foregroundColor, panel = host(s, .rgb)
        defer { panel.close() }
        #expect(panel.press("Background color"))
        #expect(panel.wait { panel.field("Red")?.value.hasPrefix("64") == true })
        #expect(panel.step("Red", up: true))
        #expect(panel.type("200", into: "Blue"))
        #expect(s.app.backgroundColor.hex == "4160C8" && s.app.foregroundColor == front)
        #expect(panel.wait { panel.field("Hex")?.value == "4160C8" })
        // A change from elsewhere is read again.
        s.app.backgroundColor = RGBA(hex: "010203", fallback: .white)
        #expect(panel.wait { panel.field("Green")?.value.hasPrefix("2") == true })
        // Passing through a field of a color between two 8-bit codes doesn't round it.
        s.app.backgroundColor = RGBA(r: 0.5, g: 0.5, b: 0.5)
        #expect(panel.wait { panel.field("Green")?.value.hasPrefix("128") == true })
        #expect(panel.type(nil, into: "Green"))
        #expect(s.app.backgroundColor == RGBA(r: 0.5, g: 0.5, b: 0.5))
    }

    /// Saturation survives black and hue survives gray, in the sliders and on to the square.
    @Test func hueOutlivesBlack() throws {
        let s = try session(.p316)
        s.app.foregroundColor = RGBA(r: 0.8, g: 0.4, b: 0.2)
        let panel = host(s, .hsb)
        defer { panel.close() }
        #expect(panel.wait { panel.field("Hue")?.value.hasPrefix("20") == true })
        #expect(panel.type("0", into: "Brightness"))
        #expect(s.app.foregroundColor.hex == "000000")
        #expect(panel.field("Hue")?.value.hasPrefix("20") == true && panel.field("Saturation")?.value.hasPrefix("75") == true)
        s.app.colorPanel.mode = .square
        #expect(panel.wait { panel.slider("Hue")?.value == "20 degrees" })
        s.app.colorPanel.mode = .hsb
        #expect(panel.wait { panel.field("Brightness") != nil })
        #expect(panel.type("80", into: "Brightness"))
        #expect(s.app.foregroundColor.hex == "CC6633")
    }

    /// The CMYK sliders of an ink document change one code and nothing else, whatever a trip through RGB would do.
    @Test(arguments: [Kind.cmyk8, .cmyk16]) func inksAreExact(_ kind: Kind) throws {
        let s = try session(kind), format = try #require(s.document.inkFormat)
        // Rich black: every RGB round trip would give another recipe.
        let recipe = CMYKSample(ink: SIMD4(format.maximum - 3, 7, format.maximum / 3, format.maximum - 1), alpha: format.maximum - 5)
        let back = CMYKSample(ink: SIMD4(1, 2, 3, 4), alpha: format.maximum)
        s.setInk(recipe, target: .foreground)
        s.setInk(back, target: .background)
        let panel = host(s, .cmyk)
        defer { panel.close() }
        for name in ["Cyan", "Magenta", "Yellow", "Black"] { #expect(panel.type(nil, into: name)) }
        #expect(s.document.foregroundInk == recipe, "passing through the fields")
        #expect(panel.type("37.5", into: "Magenta"))
        var expected = recipe
        expected.ink[1] = UInt16((0.375 * Double(format.maximum)).rounded())
        #expect(s.document.foregroundInk == expected && s.document.backgroundInk == back)
        #expect(panel.press("Background color"))
        #expect(panel.wait { panel.field("Cyan")?.value != "37.5 %" && panel.slider("Magenta") != nil })
        #expect(panel.type("100", into: "Black"))
        #expect(s.document.backgroundInk == CMYKSample(ink: SIMD4(1, 2, 3, format.maximum), alpha: format.maximum))
        #expect(s.document.foregroundInk == expected)
        // A layer mask is painted with gray values, not inks.
        s.addMask(try #require(s.document.activeLayerID), .revealAll)
        s.paintTarget = .mask
        s.app.foregroundColor = .white
        #expect(s.paintSwatch(.foreground) == .color(.white))
        #expect(panel.press("Foreground color"))
        #expect(panel.wait { panel.field("Black")?.value.hasPrefix("0") == true })
        #expect(panel.step("Black", up: true))
        #expect(s.app.foregroundColor != .white && s.document.foregroundInk == expected)
    }

    /// Dragging reuses the compiled conversions and redraws only the gradients that changed.
    @Test(arguments: [Kind.srgb8, .p316, .gray8, .lab16, .cmyk8]) func draggingCompilesNothing(_ kind: Kind) throws {
        let s = try session(kind)
        if kind.mode != .cmyk { s.app.foregroundColor = Self.sample }
        for mode in ColorPanelMode.allCases where mode != .square {
            let panel = host(s, mode), models = s.colorModels, steps = s.history.entries.count
            defer { panel.close() }
            let slider = try #require(panel.slider(mode.channels[0].name)), channels = mode.channels.count
            #expect(panel.step(slider, up: true))
            let builds = ColorConversion.buildCount, drawn = models.gradientsDrawn
            for i in 0..<6 { #expect(panel.step(slider, up: i % 2 == 0)) }
            #expect(ColorConversion.buildCount == builds, "\(kind) \(mode)")
            #expect(s.colorModels === models)
            // Two colors, and the slider being moved keeps its gradient.
            #expect(models.gradientsDrawn - drawn <= 2 * (channels - 1), "\(kind) \(mode)")
            #expect(s.history.entries.count == steps && s.app.colorPanel.recents.isEmpty)
        }
    }

    /// Each point of a gradient is the color the slider gives there, as the document shows it.
    @Test(arguments: Kind.allCases) func gradientsShowWhatTheSliderGives(_ kind: Kind) throws {
        let s = try session(kind), models = s.colorModels, swatch = s.paintSwatch(.foreground)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        for mode in ColorPanelMode.allCases {
            let numbers = mode.channels.map { ($0.range.lowerBound * 0.7 + $0.range.upperBound * 0.3) }
            for channel in mode.channels.indices {
                let image = try #require(models.gradient(channel, of: numbers, in: mode))
                #expect(models.gradient(channel, of: numbers, in: mode) === image)
                let n = image.width
                let context = try #require(CGContext(data: nil, width: n, height: 1, bitsPerComponent: 32, bytesPerRow: n * 16, space: linear,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                                         | CGBitmapInfo.byteOrder32Little.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: n, height: 1))
                let pixels = try #require(context.data).assumingMemoryBound(to: Float.self)
                let range = mode.channels[channel].range
                for i in [0, n / 3, n - 1] {
                    let value = range.lowerBound + (Double(i) + 0.5) / Double(n) * (range.upperBound - range.lowerBound)
                    var row = numbers
                    row[channel] = value
                    let shown: CGColor
                    switch try models.replacing(swatch, with: row, in: mode) {
                    case .color(let c): shown = models.space.interface.previewCGColor(c)
                    case .ink(let sample):
                        let press = try #require(s.document.cmykProfile), format = try #require(s.document.inkFormat)
                        shown = try InkPreviewTransforms.for(press).preview([sample], format: format)[0].cgColor(in: ColorProfile.sRGB.cgColorSpace)
                    }
                    let expected = try #require(shown.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components)
                    for c in 0..<3 {
                        #expect(abs(Double(pixels[i * 4 + c]) - Double(expected[c])) < 0.004, "\(kind) \(mode) \(channel) at \(i)")
                    }
                }
            }
        }
    }

    // MARK: Modes

    @Test func cmykNeedsAProfileAndSaysSo() throws {
        let missing = app(cmyk: "press.fogra39")
        let s = try session(.srgb8, app: missing)
        let reason = try #require(s.unavailableReason(.cmyk))
        #expect(reason.contains("Color Settings"))
        for mode in ColorPanelMode.allCases where mode != .cmyk { #expect(s.unavailableReason(mode) == nil) }
        // A stored mode that can't work here keeps its place and says why.
        let panel = host(s, .cmyk)
        defer { panel.close() }
        #expect(panel.shows(reason) && panel.slider("Cyan") == nil && panel.field("Cyan") == nil)
        missing.profileLibrary.settings.setProfileID(Self.press, for: .cmyk)
        #expect(s.unavailableReason(.cmyk) == nil)
        #expect(panel.wait { panel.field("Cyan") != nil && !panel.shows(reason) })
        // An ink document has its own profile.
        let inks = try session(.cmyk8, app: app(cmyk: "press.fogra39"))
        #expect(inks.unavailableReason(.cmyk) == nil)
    }

    @Test(arguments: ColorPanelMode.allCases) func theModeIsRemembered(_ mode: ColorPanelMode) {
        let defaults = TestDefaults.make("color-mode")
        #expect(ColorPanelPreferences(defaults: defaults).mode == .square)
        ColorPanelPreferences(defaults: defaults).mode = mode
        #expect(ColorPanelPreferences(defaults: defaults).mode == mode)
        defaults.set("something newer", forKey: "chroma.colorPanel.mode")
        #expect(ColorPanelPreferences(defaults: defaults).mode == .square)
    }

    /// Every mode fits the narrowest dock, and a panel too short for its controls scrolls instead of cutting them off.
    @Test(arguments: ColorPanelMode.allCases) func theSmallestDockScrolls(_ mode: ColorPanelMode) throws {
        let s = try session(.srgb8)
        for i in 0..<16 { s.app.colorPanel.use(RGBA(white: Float(i) / 16)) }
        let size = CGSize(width: WorkspaceLayout.minDockWidth, height: PanelDock.minBodyHeight)
        let panel = host(s, mode, size)
        defer { panel.close() }
        func scroll(_ v: NSView) -> NSScrollView? { (v as? NSScrollView) ?? v.subviews.lazy.compactMap(scroll).first }
        // The scroll view joins the window in a later pass than the one that builds its accessibility elements.
        #expect(panel.wait { scroll(panel.host) != nil })
        let content = try #require(scroll(panel.host)?.documentView)
        #expect(content.frame.height > size.height && content.frame.width <= size.width)
        let bounds = panel.window.convertToScreen(panel.host.convert(panel.host.bounds, to: nil))
        for control in panel.elements where [.button, .textField, .menuButton, .popUpButton].contains(control.role) && !control.label.isEmpty {
            #expect(control.frame.minX >= bounds.minX && control.frame.maxX <= bounds.maxX, "\(control.label)")
            #expect(control.frame.width >= 10, "\(control.label)")
        }
        for channel in mode == .square ? [] : mode.channels {
            let slider = try #require(panel.slider(channel.name))
            #expect(slider.frame.width >= 60, "\(channel.name)")
        }
        // With room to spare nothing scrolls, and the square takes what is left.
        let tall = host(s, mode, CGSize(width: 322, height: 400))
        defer { tall.close() }
        #expect(tall.wait { scroll(tall.host) != nil })
        let tallContent = try #require(scroll(tall.host)?.documentView)
        #expect(tallContent.frame.height <= 400)
        if mode == .square { #expect((tall.elements.first { $0.label == "Saturation and brightness" }?.frame.height ?? 0) > 250) }
    }

    // MARK: Recent colors

    @Test func recentsAreNewestFirstWithoutDuplicatesAndRemembered() {
        let defaults = TestDefaults.make("recents"), store = ColorPanelPreferences(defaults: defaults)
        let colors = (0..<20).map { RGBA(white: Float($0) / 20) }
        for c in colors { store.use(c) }
        #expect(store.recents == Array(colors.reversed().prefix(16)))
        store.use(colors[10])
        #expect(store.recents.first == colors[10] && store.recents.count == 16 && Set(store.recents.map(\.hex)).count == 16)
        // The same six digits are the same color to the person, and neither coverage nor bad numbers get in.
        store.use(RGBA(r: colors[10].r + 0.0001, g: colors[10].g, b: colors[10].b))
        store.use(RGBA(r: .nan, g: 0, b: 0))
        #expect(store.recents.first == colors[10] && store.recents.count == 16)
        store.use(RGBA(r: 1.5, g: -1, b: 0.5, a: 0.25))
        #expect(store.recents.first == RGBA(r: 1, g: 0, b: 0.5))
        #expect(ColorPanelPreferences(defaults: defaults).recents == store.recents)
        defaults.set(Data("not a list".utf8), forKey: "chroma.recentColors.v1")
        #expect(ColorPanelPreferences(defaults: defaults).recents.isEmpty)
    }

    private func drag(_ s: EditorSession, _ tool: ToolID, from a: CGPoint = CGPoint(x: 4.5, y: 4.5), to b: CGPoint = CGPoint(x: 20.5, y: 20.5)) {
        s.setActiveTool(tool)
        let start = ToolEvent(location: a), end = ToolEvent(location: b)
        s.activeTool.mouseDown(start, s)
        s.activeTool.mouseDragged(end, s)
        s.activeTool.mouseUp(end, s)
    }

    /// Every way to lay a paint color down, in every kind of document that has it.
    @Test(arguments: Kind.allCases) func usingAColorRecordsIt(_ kind: Kind) throws {
        let s = try session(kind), recents = { s.app.colorPanel.recents.map(\.hex) }
        let inks = kind.mode == .cmyk
        var last: String?
        /// Runs one edit with a new color and expects exactly that color, as sRGB, in front.
        func check(_ name: String, _ i: Int, _ edit: () -> Void) throws {
            let srgb = RGBA(r: Float(40 + i * 12) / 255, g: Float(90 + i * 5) / 255, b: Float(150 - i * 9) / 255)
            s.setPaintSwatch(recent: srgb, .foreground)
            #expect(s.app.colorPanel.recents.first?.hex == last, "\(name): choosing is not using")
            let count = s.history.entries.count
            edit()
            s.endPendingToolEdits()
            try #require(s.history.entries.count == count + 1, "\(kind) \(name) made no step")
            let front = try #require(s.app.colorPanel.recents.first, "\(kind) \(name)")
            // What the chip shows is what is remembered.
            let shown: RGBA
            if inks { shown = try #require(s.activeInkSwatches).foregroundRGB } else if kind.mode == .grayscale {
                let code = s.document.constrainInterfaceColor(s.app.foregroundColor)
                let onScreen = InterfaceColors.working(s.document.colorProfile.rgbRepresentation).toSwatch(code)
                shown = kind == .gray32 ? onScreen : s.document.previewInterfaceColor(code)
            } else { shown = srgb }
            let a = front.bytes, b = shown.bytes
            #expect(abs(a.r - b.r) <= 1 && abs(a.g - b.g) <= 1 && abs(a.b - b.b) <= 1, "\(kind) \(name): \(front.hex) for \(shown.hex)")
            last = front.hex
        }
        try check("pencil", 0) { drag(s, .pencil) }
        try check("brush", 1) { drag(s, .brush) }
        let paint: () -> RGBA = { s.document.grayCodeFromInterface(s.app.foregroundColor) }
        if inks {
            try check("fill", 2) { if let ink = s.document.foregroundInk { s.fillInks(ink) } }
        } else {
            try check("fill", 2) { s.fillSelection(with: paint()) }
        }
        try check("bucket", 3) { drag(s, .paintBucket, to: CGPoint(x: 4.5, y: 4.5)) }
        let before = recents()
        // Undoing and redoing a step isn't using its color again, and the eraser uses none.
        s.setPaintSwatch(recent: .white, .foreground)
        s.undo()
        s.redo()
        drag(s, .eraser)
        s.endPendingToolEdits()
        #expect(recents() == before)
        guard !inks else { return }
        s.setSelection(Selection(rect: IntRect(x: 6, y: 6, width: 10, height: 10), canvas: s.document.size), name: "Marquee")
        try check("stroke", 4) { s.strokeSelection(width: 2, color: paint(), location: .inside, blendMode: .normal, opacity: 1) }
        s.setSelection(nil, name: "Deselect")
        try check("fill layer", 5) { s.addSolidColorLayer(paint()) }
    }

    @Test func pathsShapesAndTypeRecordTheirColor() throws {
        let s = try session(.srgb8)
        let teal = RGBA(hex: "1C7A7A", fallback: .white), red = RGBA(hex: "B03020", fallback: .white), blue = RGBA(hex: "2040B0", fallback: .white)
        let corners = [CGPoint(x: 4, y: 4), CGPoint(x: 26, y: 4), CGPoint(x: 15, y: 26)].map { PathAnchor($0) }
        let path = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: corners, isClosed: true)])
        s.perform("Work Path") { $0.workPath = path }
        s.selectPath(path.id)
        s.app.foregroundColor = teal
        s.fillPath(color: teal)
        #expect(s.app.colorPanel.recents.map(\.hex) == [teal.hex])
        s.app.foregroundColor = red
        s.strokePath(with: .pencil)
        #expect(s.app.colorPanel.recents.map(\.hex) == [red.hex, teal.hex])
        s.app.foregroundColor = blue
        drag(s, .rectangle)
        s.endPendingToolEdits()
        #expect(s.app.colorPanel.recents.first?.hex == blue.hex)

        s.app.foregroundColor = teal
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        s.viewSize = view.bounds.size
        s.setActiveTool(.text)
        let click = ToolEvent(location: CGPoint(x: 8, y: 20), viewLocation: CGPoint(x: 8, y: 20))
        s.activeTool.mouseDown(click, s)
        s.activeTool.mouseUp(click, s)
        let editor = InlineTextEditorController(session: s, layerID: try #require(s.textEditingLayerID), hostView: view)
        editor.insert("A")
        #expect(s.app.colorPanel.recents.first?.hex == blue.hex, "typing hasn't finished")
        editor.end(commit: true)
        #expect(s.app.colorPanel.recents.first?.hex == teal.hex)
    }

    /// A stroke is remembered by the color it was painted with, even when the swatch changes before it is committed.
    @Test(arguments: [Kind.srgb8, .cmyk8]) func theColorIsTheOneAtThePress(_ kind: Kind) throws {
        let s = try session(kind)
        s.setPaintSwatch(recent: RGBA(hex: "3070A0", fallback: .white), .foreground)
        let used = kind == .cmyk8 ? try #require(s.activeInkSwatches).foregroundRGB.hex : "3070A0"
        s.setActiveTool(.brush)
        let a = ToolEvent(location: CGPoint(x: 6.5, y: 6.5)), b = ToolEvent(location: CGPoint(x: 24.5, y: 6.5))
        s.activeTool.mouseDown(a, s)
        s.setPaintSwatch(recent: RGBA(hex: "D02020", fallback: .white), .foreground)
        s.activeTool.mouseDragged(b, s)
        s.activeTool.mouseUp(b, s)
        s.endPendingToolEdits()
        #expect(s.app.colorPanel.recents.map(\.hex) == [used])
    }

    /// Only an edit that happened uses its color.
    @Test func refusedEditsRecordNothing() throws {
        let s = try session(.srgb8), id = try #require(s.document.activeLayerID)
        s.app.foregroundColor = RGBA(hex: "3070A0", fallback: .white)
        func tryEverything(_ why: String) {
            drag(s, .pencil)
            s.endPendingToolEdits()
            s.fillSelection(with: s.app.foregroundColor)
            drag(s, .paintBucket, to: CGPoint(x: 4.5, y: 4.5))
            s.endPendingToolEdits()
            #expect(s.app.colorPanel.recents.isEmpty, "\(why)")
        }
        s.document.updateLayer(id) { $0.locks = .all }
        s.commit("Lock")
        tryEverything("locked")
        s.document.updateLayer(id) { $0.locks = []; $0.isVisible = false }
        s.commit("Hide")
        tryEverything("hidden")
        s.document.updateLayer(id) { $0.isVisible = true }
        s.commit("Show")
        // A stroke that Escape takes back.
        s.setActiveTool(.pencil)
        s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 4.5, y: 4.5)), s)
        s.activeTool.cancelPending(s)
        #expect(s.app.colorPanel.recents.isEmpty)
        // A mask is painted with the swatch too.
        s.addMask(id, .revealAll)
        s.paintTarget = .mask
        drag(s, .pencil)
        s.endPendingToolEdits()
        #expect(s.app.colorPanel.recents.map(\.hex) == ["3070A0"])
    }

    /// A recent color keeps its look in a document with other numbers for it.
    @Test func recentsKeepTheirLookBetweenDocuments() throws {
        let app = app(), p3 = try session(.p316, app: app)
        p3.app.foregroundColor = RGBA(r: 0.5, g: 0.4, b: 0.3)
        p3.fillSelection(with: p3.app.foregroundColor)
        let recent = try #require(app.colorPanel.recents.first)
        #expect(recent.hex != p3.app.foregroundColor.hex)
        p3.setPaintSwatch(recent: recent, .background)
        let a = app.backgroundColor, b = app.foregroundColor
        #expect(abs(a.r - b.r) < 0.002 && abs(a.g - b.g) < 0.002 && abs(a.b - b.b) < 0.002)
        let lab = try session(.lab16, app: app)
        lab.setPaintSwatch(recent: RGBA(r: 0.7, g: 0.2, b: 0.2), .foreground)
        lab.fillSelection(with: app.foregroundColor)
        let back = try #require(app.colorPanel.recents.first?.bytes)
        #expect(abs(back.r - 179) <= 1 && abs(back.g - 51) <= 1 && abs(back.b - 51) <= 1)
    }
}

private extension RGBA {
    init(hex: String, fallback: RGBA) { self = RGBA(hex: hex) ?? fallback }
}
