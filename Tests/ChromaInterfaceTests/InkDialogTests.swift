import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Synchronization
import Testing

/// The dialogs of a native CMYK document: the ink picker and Posterize on plates. They are the real ones, built by
/// `DialogHost` in an offscreen window, read and operated through accessibility, and checked against the exact codes.
@MainActor @Suite(.serialized) struct InkDialogTests {
    private struct Host: View {
        let session: EditorSession
        var body: some View {
            VStack { if let request = session.activeDialog { DialogHost(request: request) } }
                .environment(session)
                .environment(session.app)
        }
    }

    private func open(_ session: EditorSession) -> HostedPanel {
        HostedPanel(Host(session: session), size: CGSize(width: 640, height: 480), hasKeyboard: true)
    }

    private func app() -> AppModel {
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("ink-dialogs")), files: [])
        return app
    }

    private static let inks = ["Cyan", "Magenta", "Yellow", "Black"]

    private func expectEveryControlExplained(_ panel: HostedPanel, _ what: String) {
        let operable: Set<NSAccessibility.Role> = [.button, .checkBox, .textField, .slider, .popUpButton, .menuButton]
        let controls = panel.elements.filter { operable.contains($0.role) }
        #expect(!controls.isEmpty)
        for control in controls where !["OK", "Cancel"].contains(control.label) {
            #expect(!control.label.isEmpty, "\(what): \(control.role.rawValue) at \(control.frame) has no name")
            #expect(!control.help.isEmpty, "\(what): \(control.label) has no help")
        }
    }

    // MARK: Ink picker

    /// Codes that no rounded percentage gives back, and coverage below full.
    private static func awkward(_ format: CMYKFormat) -> CMYKSample {
        format == .cmyk8 ? CMYKSample(ink: SIMD4(41, 111, 254, 1), alpha: 200) : CMYKSample(ink: SIMD4(40_001, 12_346, 65_534, 1), alpha: 51_234)
    }

    private func inkSession(_ format: CMYKFormat, _ ink: CMYKSample, _ target: ColorTarget = .foreground) -> EditorSession {
        let document = Document(size: IntSize(width: 8, height: 8), inkFormat: format, profile: try! .generic(), background: .paper(format))
        let session = EditorSession(document: document, name: "Ink", app: app())
        session.setInk(ink, target: target)
        session.activeDialog = .colorPicker(target)
        return session
    }

    /// What the document's own profile says the recipe looks like, worked out here from the ICC transform.
    private func appearance(_ ink: CMYKSample, _ session: EditorSession) throws -> String {
        let format = try #require(session.document.inkFormat), profile = try #require(session.document.cmykProfile)
        let icc = try #require(ColorProfile.sRGB.cgColorSpace.copyICCData() as Data?)
        let transform = try InkColorTransform(sourceProfile: profile, destinationICC: icc)
        let rgb = try transform.convert((0..<4).map { Float(ink.ink[$0]) / Float(format.maximum) })
        return colorDescription(RGBA(r: rgb[0], g: rgb[1], b: rgb[2], a: Float(ink.alpha) / Float(format.maximum)))
    }

    private func chip(_ name: String, _ panel: HostedPanel) -> String? { panel.elements.first { $0.label == name }?.value }

    private func ok(_ session: EditorSession, _ panel: HostedPanel) {
        #expect(panel.press("OK"))
        #expect(panel.wait { session.activeDialog == nil })
    }

    @Test(arguments: CMYKFormat.allCases, [ColorTarget.foreground, .background])
    func anUneditedOKKeepsTheExactCodes(format: CMYKFormat, target: ColorTarget) throws {
        let ink = Self.awkward(format), session = inkSession(format, ink, target)
        let panel = open(session)
        defer { panel.close() }
        for name in Self.inks {
            _ = try #require(panel.slider(name), "\(name) has a slider")
            _ = try #require(panel.field(name), "\(name) has a field")
            // Passing through a field is not an edit.
            #expect(panel.type(nil, into: name))
        }
        expectEveryControlExplained(panel, "\(format)")
        ok(session, panel)
        #expect((target == .foreground ? session.document.foregroundInk : session.document.backgroundInk) == ink)
        #expect(session.history.entries.count == 1)
    }

    @Test(arguments: CMYKFormat.allCases)
    func aSliderOrFieldChangesOnlyItsOwnInkAndTheChipFollowsTheProfile(format: CMYKFormat) throws {
        let ink = Self.awkward(format), session = inkSession(format, ink)
        let panel = open(session)
        defer { panel.close() }
        try #require(chip("New ink", panel) == (try appearance(ink, session)))
        #expect(chip("Current ink", panel) == (try appearance(ink, session)))

        // Codes for a typed percentage are the nearest the document stores.
        let typed = format == .cmyk8 ? "62.35" : "62.345"
        #expect(panel.type(typed, into: "Magenta"))
        var expected = ink
        expected.ink.y = format == .cmyk8 ? 159 : 40_858
        #expect(chip("New ink", panel) == (try appearance(expected, session)))
        #expect(panel.field("Magenta")?.value.hasPrefix(typed) == true, "the typed number stays")

        #expect(panel.step("Black", up: true))
        #expect(panel.step("Black", up: true))
        #expect(panel.wait { panel.field("Black")?.value.hasPrefix("0") == false }, "the field follows its slider")
        let black = try #require(panel.field("Black").flatMap { NumberText.parse($0.value) })
        expected.ink.w = UInt16((black / 100 * Double(format.maximum)).rounded())
        #expect(expected.ink.w > ink.ink.w)
        #expect(chip("New ink", panel) == (try appearance(expected, session)))
        #expect(chip("Current ink", panel) == (try appearance(ink, session)), "the ink it opened with stays beside it")
        #expect(session.document.foregroundInk == ink, "nothing changes before OK")
        ok(session, panel)
        #expect(session.document.foregroundInk == expected)
    }

    @Test(arguments: CMYKFormat.allCases)
    func theCurrentChipGoesBackToTheStartingCodes(format: CMYKFormat) throws {
        let ink = Self.awkward(format), session = inkSession(format, ink)
        let panel = open(session)
        defer { panel.close() }
        try #require(panel.type("80", into: "Cyan"))
        #expect(chip("New ink", panel) != chip("Current ink", panel))
        #expect(panel.press("Current ink"))
        #expect(panel.wait { chip("New ink", panel) == chip("Current ink", panel) })
        ok(session, panel)
        #expect(session.document.foregroundInk == ink)
    }

    @Test(arguments: CMYKFormat.allCases)
    func presetsTotalInkAndHexStillWork(format: CMYKFormat) throws {
        let session = inkSession(format, Self.awkward(format)), profile = try #require(session.document.cmykProfile)
        let panel = open(session)
        defer { panel.close() }
        func total() -> String? { panel.elements.first { $0.label == "Total ink" }?.value }
        #expect(panel.shows(profile.name))

        #expect(panel.press("K-only black"))
        #expect(panel.wait { total() == "100%" })
        try #require(chip("New ink", panel) == (try appearance(.black(format), session)))
        #expect(panel.press("Paper white"))
        #expect(panel.wait { total() == "0%" })
        #expect(chip("New ink", panel) == (try appearance(.paper(format), session)))

        #expect(panel.button("Convert sRGB")?.isEnabled == false)
        #expect(panel.button("Convert sRGB")?.help == "Enter an sRGB hex color.")
        #expect(panel.type("00FF00", into: "sRGB hex"))
        #expect(panel.wait { panel.button("Convert sRGB")?.isEnabled == true })
        #expect(panel.press("Convert sRGB"))
        let separated = try profile.separating(try #require(RGBA(hex: "00FF00")), from: .sRGB, format: format)
        #expect(chip("New ink", panel) == (try appearance(separated, session)))
        #expect(panel.elements.contains { $0.value.hasPrefix("Outside print gamut") || $0.label.hasPrefix("Outside print gamut") })
        ok(session, panel)
        #expect(session.document.foregroundInk == separated)
    }

    @Test(arguments: [false, true]) func cancelAndEscapeKeepTheInk(escape: Bool) throws {
        let ink = Self.awkward(.cmyk16), session = inkSession(.cmyk16, ink)
        let panel = open(session)
        defer { panel.close() }
        try #require(panel.type("80", into: "Cyan"))
        if escape { panel.key(.escape) } else { #expect(panel.press("Cancel")) }
        #expect(panel.wait { session.activeDialog == nil })
        #expect(session.document.foregroundInk == ink)
    }

    // MARK: Posterize

    enum Area: CaseIterable { case everything, hard, soft }

    private static let size = IntSize(width: 300, height: 40)

    /// Ramps over two tiles, with coverage from none to full and ink under the empty pixels.
    private static func plates(_ format: CMYKFormat, size: IntSize = Self.size) -> CMYKRaster {
        let scale = format == .cmyk16 ? 257 : 1
        var raster = CMYKRaster(format: format)
        raster.edit(IntRect(size: size)) { p, _ in
            func code(_ v: Int) -> UInt16 { UInt16(max(0, v % 256 * scale - (format == .cmyk16 ? (p.x * 31 + p.y) % 200 : 0))) }
            return CMYKSample(ink: SIMD4(code(p.x), code(p.x + 64), code(255 - p.x % 256), code(p.y * 6)),
                              alpha: p.x % 16 == 0 ? 0 : p.x % 16 == 1 ? format.maximum / 3 : format.maximum)
        }
        return raster
    }

    private static func selection(_ area: Area) -> Selection? {
        guard area != .everything else { return nil }
        var mask = GrayBuffer(size: size)
        for y in 5..<30 {
            for x in 40..<280 { mask.data[y * size.width + x] = area == .hard ? 255 : UInt8(x % 256) }
        }
        return Selection(mask: mask)
    }

    private func posterizeSession(_ format: CMYKFormat, _ area: Area = .everything, size: IntSize = Self.size) throws -> EditorSession {
        var document = Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
        var layer = Layer(name: "Plates", content: .inks(Self.plates(format, size: size)))
        layer.opacity = 1
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        document.selection = Self.selection(area)
        return EditorSession(document: document, name: "Plates", app: app())
    }

    private func samples(_ document: ChromaCore.Document) throws -> [CMYKSample] {
        let raster = try #require(document.activeLayer?.inkRaster)
        return (0..<document.size.height).flatMap { y in (0..<document.size.width).map { raster.sample(at: IntPoint(x: $0, y: y)) } }
    }

    /// The definition, apart from the engine: each ink falls in one of `levels` equal bins and takes that bin's step,
    /// and the selection moves it that part of the way. Empty pixels keep their hidden ink.
    private func posterized(_ input: [CMYKSample], _ levels: Int, _ format: CMYKFormat, _ selection: Selection?) -> [CMYKSample] {
        let top = Double(format.maximum)
        return input.enumerated().map { i, sample in
            let x = i % Self.size.width, y = i / Self.size.width
            let weight = selection.map { Double($0.mask[x, y]) / 255 } ?? 1
            guard sample.alpha > 0, weight > 0 else { return sample }
            var result = sample
            for c in 0..<4 {
                let old = Double(sample.ink[c]), bin = (old * Double(levels) / (top + 1)).rounded(.down)
                let step = (bin * top / Double(levels - 1)).rounded()
                result.ink[c] = UInt16((old + (step - old) * weight).rounded())
            }
            return result
        }
    }

    /// Equal within a code: the two round a half apart.
    private func agree(_ a: [CMYKSample], _ b: [CMYKSample]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { a, b in
            a.alpha == b.alpha && (0..<4).allSatisfy { abs(Int(a.ink[$0]) - Int(b.ink[$0])) <= 1 }
        }
    }

    /// The preview comes from a task, which runs only while the test itself waits.
    private func shows(_ panel: HostedPanel, _ done: () throws -> Bool) async rethrows -> Bool {
        try await eventually(step: panel.settle, done)
    }

    private func versions(_ session: EditorSession) -> [TileCoord: UInt64]? { session.document.activeLayer?.inkRaster?.tiles.mapValues(\.version) }

    enum Ending: CaseIterable { case cancel, escape, escapeInField, dismissed, windowClosed }

    @Test(arguments: CMYKFormat.allCases, Ending.allCases)
    func posterizePreviewsOnTheCanvasAndEveryEndingButOKTakesItBack(format: CMYKFormat, ending: Ending) async throws {
        let session = try posterizeSession(format, .soft)
        let before = try samples(session.document), tiles = try #require(versions(session)), picture = session.compositeImage()
        session.runAdjustment(.posterize)
        let panel = open(session)
        var isOpen = true
        defer { if isOpen { panel.close() } }
        try #require(await eventually(within: 1, step: panel.settle) { session.isPreviewing }, "the dialog starts a preview")
        let four = posterized(before, 4, format, session.document.selection)
        try #require(await shows(panel) { (try? samples(session.document)).map { agree($0, four) } == true }, "the opening value previews")
        #expect(session.compositeImage().pixel(150, 10) != picture.pixel(150, 10), "the canvas shows it")
        #expect(session.compositeImage().pixel(10, 35) == picture.pixel(10, 35), "outside the selection it doesn't change")
        #expect(session.history.entries.count == 1)

        #expect(panel.type("2", into: "Levels"))
        let two = posterized(before, 2, format, session.document.selection)
        #expect(await shows(panel) { (try? samples(session.document)).map { agree($0, two) } == true }, "a typed value previews from the original")

        switch ending {
        case .cancel: #expect(panel.press("Cancel"))
        case .escape: panel.key(.escape)
        case .escapeInField:
            let field = try #require((panel.field("Levels")?.node as? NSCell)?.controlView)
            #expect(panel.window.makeFirstResponder(field))
            panel.key(.escape)
        case .dismissed: session.activeDialog = nil
        case .windowClosed:
            panel.close()
            isOpen = false
        }
        #expect(await shows(panel) { versions(session) == tiles }, "the same untouched tiles")
        #expect(try samples(session.document) == before)
        #expect(session.compositeImage().pixel(150, 10) == picture.pixel(150, 10))
        #expect(!session.isPreviewing)
        #expect(session.history.entries.count == 1)
        #expect(!session.isDirty)
    }

    @Test(arguments: CMYKFormat.allCases, Area.allCases)
    func posterizeOKAddsOneStepWithThePreviewedPixels(format: CMYKFormat, area: Area) async throws {
        let session = try posterizeSession(format, area)
        let before = try samples(session.document), tiles = versions(session)
        session.runAdjustment(.posterize)
        let panel = open(session)
        defer { panel.close() }
        _ = try #require(panel.slider("Levels"), "Levels has a slider")
        for _ in 0..<3 { try #require(panel.step("Levels", up: true)) }
        #expect(panel.field("Levels")?.value.hasPrefix("7") == true, "the field follows its slider")
        let seven = posterized(before, 7, format, session.document.selection)
        #expect(await shows(panel) { (try? samples(session.document)).map { agree($0, seven) } == true })
        let preview = try samples(session.document)
        expectEveryControlExplained(panel, "Posterize")
        ok(session, panel)
        #expect(session.history.entries.map(\.name) == ["Open", "Posterize"])
        #expect(try samples(session.document) == preview)
        session.undo()
        #expect(versions(session) == tiles)
        session.redo()
        #expect(try samples(session.document) == preview)
        #expect(session.history.entries.count == 2)
    }

    /// OK uses the number in the field even when its preview hasn't been drawn, and with the preview turned off.
    @Test(arguments: CMYKFormat.allCases, [false, true])
    func posterizeOKDoesNotNeedThePreview(format: CMYKFormat, off: Bool) async throws {
        let session = try posterizeSession(format)
        let before = try samples(session.document)
        session.runAdjustment(.posterize)
        let panel = open(session)
        defer { panel.close() }
        _ = try #require(panel.slider("Levels"), "Levels has a slider")
        try #require(await shows(panel) { (try? samples(session.document)) != before }, "the opening value previews")
        if off {
            let toggle = try #require(panel.elements.first { $0.label == "Preview" })
            #expect((toggle.node as AnyObject).accessibilityPerformPress?() == true)
            #expect(await shows(panel) { (try? samples(session.document)) == before }, "turning the preview off shows the original")
        }
        #expect(panel.type("3", into: "Levels"))
        #expect(panel.press("OK"))
        #expect(await shows(panel) { session.activeDialog == nil })
        #expect(agree(try samples(session.document), posterized(before, 3, format, nil)))
        #expect(session.history.entries.map(\.name) == ["Open", "Posterize"])
    }

    /// A layer big enough that its preview is still being worked out when the next value, Cancel or Undo comes.
    @Test(arguments: [false, true]) func aLateResultNeverReachesTheDocument(undo: Bool) async throws {
        let size = IntSize(width: 1280, height: 768)
        let session = try posterizeSession(.cmyk16, size: size)
        let tiles = try #require(versions(session)), original = Set(tiles.values)
        session.runAdjustment(.posterize)
        let panel = open(session)
        defer { panel.close() }
        _ = try #require(panel.slider("Levels"), "Levels has a slider")
        try #require(await shows(panel) { versions(session) != tiles }, "the opening value previews")
        var seen: [Set<UInt64>] = []
        func watch(_ seconds: Double) async {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                panel.settle()
                try? await Task.sleep(for: .milliseconds(2))
                let now = Set((versions(session) ?? [:]).values)
                if seen.last != now { seen.append(now) }
            } while Date() < end
        }
        // Long enough for the work to start each time, not to finish.
        for _ in 0..<4 {
            #expect(panel.step("Levels", up: true))
            await watch(0.14)
        }
        if undo { session.undo() } else { #expect(panel.press("Cancel")) }
        #expect(Set((versions(session) ?? [:]).values) == original)
        seen = []
        await watch(2)
        #expect(seen == [original], "nothing arrives after the dialog let go")
        #expect(session.history.entries.count == 1)
    }

    /// Work that finishes after a newer value is on the canvas, or after the preview was turned off.
    @Test(arguments: [false, true]) func anOlderResultDoesNotReplaceANewerOne(off: Bool) async throws {
        let session = try posterizeSession(.cmyk16)
        let preview = LayerPreview(), started = Mutex(false), finished = Mutex(false), gate = DispatchSemaphore(value: 0)
        defer { preview.cancel(session) }
        func edit(_ levels: Int, slow: Bool = false) -> LayerPreview.Edit {
            LayerPreview.Edit(pixels: { _, _, _ in }, inks: { raster, size, selection in
                if slow {
                    started.withLock { $0 = true }
                    gate.wait()
                }
                try raster.apply(.posterize(levels: levels), bounds: IntRect(size: size), selection: selection)
                if slow { finished.withLock { $0 = true } }
            })
        }
        let original = versions(session)
        #expect(preview.begin(session) == nil)
        preview.update(session, delay: .zero, edit(2, slow: true))
        try #require(await eventually { started.withLock { $0 } })
        if off {
            preview.setEnabled(false, session, edit(2))
        } else {
            preview.update(session, delay: .zero, edit(5))
            #expect(await eventually { versions(session) != original })
        }
        let shown = versions(session)
        gate.signal()
        #expect(await eventually { finished.withLock { $0 } })
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(versions(session) == shown)
        #expect((shown == original) == off)
    }

    enum Blocked: CaseIterable { case locked, hidden }

    @Test(arguments: CMYKFormat.allCases, Blocked.allCases)
    func posterizeSaysWhyALayerCantBeEdited(format: CMYKFormat, blocked: Blocked) async throws {
        let session = try posterizeSession(format)
        let id = try #require(session.document.activeLayerID), tiles = versions(session)
        session.modifyWithoutHistory { d in
            d.updateLayer(id) { if blocked == .locked { $0.locks = [.pixels] } else { $0.isVisible = false } }
        }
        let reason = try #require(session.pixelEditProblem)
        session.activeDialog = .adjustment(.posterize)
        let panel = open(session)
        defer { panel.close() }
        #expect(await shows(panel) { panel.button("OK")?.isEnabled == false })
        #expect(panel.button("OK")?.help == reason)
        #expect(panel.elements.contains { $0.role == .staticText && "\($0.label)\($0.value)".contains(reason) }, "the dialog says it too")
        #expect(!session.isPreviewing)
        panel.key(.return)
        session.applyAdjustment(.posterize(levels: 3))
        #expect(versions(session) == tiles)
        #expect(session.history.entries.count == 1)
    }
}
