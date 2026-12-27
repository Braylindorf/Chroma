import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Steps a dialog shares with its siblings: Rotate Canvas goes through the session's rotate command, Layer Style
/// takes its live edits back when it goes away without a button, adjustments ask the gate as they appear, and a CMYK
/// document starts in the Color Settings profile.
///
/// The dialogs are the real ones, built by `DialogHost` in an offscreen window and driven with its fields and keys.
/// The host shows the requested dialog in the window itself rather than as a sheet: a sheet's `onDisappear` waits for
/// its closing animation, which never runs in a test process.
@MainActor @Suite(.serialized) struct DialogEntryPointTests {
    // MARK: Hosting

    private struct Host: View {
        let session: EditorSession
        var body: some View {
            VStack {
                if let request = session.activeDialog { DialogHost(request: request) }
            }
            .frame(width: 900, height: 700)
            .environment(session)
            .environment(session.app)
        }
    }

    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }

    private func pump(_ seconds: Double = 0.06) async {
        let end = Date().addingTimeInterval(seconds)
        var turns = 0
        while Date() < end || turns < 4 {
            turns += 1
            spin()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func host(_ session: EditorSession, appearance: NSAppearance.Name? = nil,
                      _ body: (NSWindow) async throws -> Void) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = NSHostingView(rootView: Host(session: session))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await pump()
        try await body(window)
    }

    private func fields(in view: NSView?) -> [NSTextField] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { fields(in: $0) }
    }

    /// Replaces the text of the field showing `old`, as typing over it does, until `took`. Other suites' windows can
    /// take the focus between two steps, so a lost field is focused again. It gives up after the time and the tries, as
    /// `eventually` does.
    private func type(_ text: String, over old: String, in window: NSWindow, until took: () -> Bool) async throws {
        let end = Date().addingTimeInterval(30)
        var tries = 0
        while !took(), Date() < end || tries < 100 {
            tries += 1
            if let field = fields(in: window.contentView).first(where: { [old, text].contains($0.stringValue) }),
               window.makeFirstResponder(field) {
                await pump(0.02)
                if let editor = window.firstResponder as? NSTextView {
                    editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                }
            }
            await pump(0.02)
        }
        try #require(took(), "typed \(text) over \(old)")
    }

    private enum Key { case ok, cancel }

    private func send(_ key: Key, to window: NSWindow) -> Bool {
        let text = key == .ok ? "\r" : "\u{1b}"
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: key == .ok ? 36 : 53) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    /// Presses the key for a dialog's OK or Cancel button. False when the button is disabled.
    private func press(_ key: Key, in window: NSWindow) async -> Bool {
        let handled = send(key, to: window)
        await pump()
        return handled
    }

    // MARK: Rotate Canvas

    private static let size = IntSize(width: 48, height: 32)

    private func stripes() -> ChromaCore.Document {
        var buffer = PixelBuffer(width: Self.size.width, height: Self.size.height)
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width {
                buffer.setPixel(x, y, (x / 3 + y / 5).isMultiple(of: 2) ? SIMD4(1, 0.2, 0, 1) : SIMD4(0, 0.3, 0.9, 1))
            }
        }
        return Document(size: Self.size, layers: [.pixels("Stripes", buffer: buffer, at: .zero, format: .rgba8)])
    }

    private func pixels(_ document: ChromaCore.Document) throws -> [SIMD4<Float>] {
        let raster = try #require(document.layers.first?.raster)
        return (0..<document.size.height).flatMap { y in
            (0..<document.size.width).map { raster.pixel(atDocument: IntPoint(x: $0, y: y)) }
        }
    }

    @Test func rotateCanvasDialogUsesTheChosenInterpolationAndFitsTheResult() async throws {
        var results: [[SIMD4<Float>]] = []
        for interpolation in [Interpolation.nearestNeighbor, .bilinear] {
            let app = AppModel()
            app.toolOptions.selection.interpolation = interpolation
            let original = stripes()
            let session = EditorSession(document: original, name: "Rotate", app: app)
            session.viewport = Viewport(zoom: 3, center: CGPoint(x: 5, y: 7))
            let steps = session.history.entries.count
            session.activeDialog = .rotateCanvas
            try await host(session) { window in
                // OK stays disabled until the dialog has an angle.
                try await type("30", over: "0", in: window) {
                    session.activeDialog == nil || send(.ok, to: window)
                }
                await pump()
            }
            #expect(session.activeDialog == nil)

            let expected = ImageOps.rotateCanvas(original, .arbitrary(degrees: 30), interpolation: interpolation)
            try #require(expected.size != original.size)
            #expect(session.document.size == expected.size)
            let rotated = try pixels(session.document)
            #expect(try rotated == pixels(expected), "rotated with \(interpolation)")
            results.append(rotated)

            let fit = Viewport.fit(expected.size, in: session.viewSize, allowUpscale: true)
            #expect(session.viewport.zoom == fit.zoom && session.viewport.center == fit.center, "the result fits the view")

            #expect(session.history.entries.count == steps + 1)
            #expect(session.history.current.name == "Rotate Canvas")
            session.undo()
            #expect(session.document.size == original.size)
            #expect(try pixels(session.document) == pixels(original))
        }
        #expect(results[0] != results[1], "the two interpolations give different pixels")
    }

    // MARK: Layer Style

    private func styleDefaults() -> LayerStyleDefaults { LayerStyleDefaults(store: TestDefaults.make("dialog-styles")) }

    private let newerLight: GlobalLight = {
        var light = GlobalLight()
        light.angle = 12
        light.altitude = 34
        return light
    }()

    /// A layer with a committed stroke, and a committed light the dialog's Angle field shows as 77.
    private func styledSession() throws -> (session: EditorSession, layer: LayerID) {
        var document = Document(size: Self.size, background: .white)
        var layer = Layer.pixels("Styled")
        var style = LayerStyle()
        style.stroke = StrokeEffect()
        layer.style = style
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        document.globalLight.angle = 77
        return (EditorSession(document: document, name: "Style", app: AppModel()), layer.id)
    }

    /// Opens Layer Style with a Drop Shadow switched on and the global light turned to 45°, both live.
    private func openWithLiveEdits(_ session: EditorSession, _ id: LayerID, in window: NSWindow) async throws {
        session.openLayerStyle(id, page: .effect(.dropShadow), enable: true)
        try await type("45", over: "77", in: window) { session.document.globalLight.angle == 45 }
        try #require(session.document.layer(id)?.style?.dropShadow?.isEnabled == true)
        try #require(session.committedDocument.layer(id)?.style?.dropShadow == nil)
        try #require(session.committedDocument.globalLight.angle == 77)
    }

    /// The document shows nothing history doesn't hold.
    private func expectNoUncommittedStyle(_ session: EditorSession, _ id: LayerID) {
        let live = session.document.layer(id), saved = session.committedDocument.layer(id)
        #expect(live?.style == saved?.style)
        #expect(live?.blendMode == saved?.blendMode && live?.opacity == saved?.opacity && live?.fillOpacity == saved?.fillOpacity)
        #expect(session.document.globalLight == session.committedDocument.globalLight)
    }

    /// The request is cleared, as when the window closes, or another dialog takes the sheet over.
    @Test(arguments: [nil, DialogRequest.rotateCanvas])
    func layerStyleDismissedWithoutAButtonRestoresTheLayer(next: DialogRequest?) async throws {
        let (session, id) = try styledSession()
        let before = session.document
        try await host(session) { window in
            try await openWithLiveEdits(session, id, in: window)
            session.activeDialog = next
            await pump()
        }
        #expect(session.document.layer(id)?.style == before.layer(id)?.style)
        #expect(session.document.globalLight == before.globalLight)
        #expect(session.history.entries.count == 1)
        expectNoUncommittedStyle(session, id)
    }

    @Test func layerStyleOKKeepsItsOneStepAfterTheDialogGoes() async throws {
        let (session, id) = try styledSession()
        try await host(session) { window in
            try await openWithLiveEdits(session, id, in: window)
            #expect(await press(.ok, in: window))
        }
        #expect(session.activeDialog == nil)
        #expect(session.document.layer(id)?.style?.dropShadow?.isEnabled == true)
        #expect(session.document.globalLight.angle == 45)
        #expect(session.history.entries.map(\.name) == ["Open", "Layer Style"])
        expectNoUncommittedStyle(session, id)
        session.undo()
        #expect(session.document.layer(id)?.style?.dropShadow == nil)
        #expect(session.document.globalLight.angle == 77)
    }

    /// Edits made between Cancel and the dialog's removal stay.
    @Test func layerStyleCancelActsOnce() async throws {
        let (session, id) = try styledSession()
        let editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: styleDefaults())
        editor.start()
        editor.setEnabled(.dropShadow, true)
        editor.light.angle = 45
        editor.cancel()
        expectNoUncommittedStyle(session, id)
        #expect(session.history.entries.count == 1)

        var newer = LayerStyle()
        newer.satin = SatinEffect()
        session.setLayerStyle(id, newer, commit: "Newer")
        session.setGlobalLight(newerLight, commit: "Newer Light")
        editor.cancel()
        #expect(session.document.layer(id)?.style == newer)
        #expect(session.document.globalLight == newerLight)
        #expect(session.history.entries.count == 3)

        let (pressed, other) = try styledSession()
        try await host(pressed) { window in
            try await openWithLiveEdits(pressed, other, in: window)
            #expect(await press(.cancel, in: window))
        }
        #expect(pressed.activeDialog == nil)
        #expect(pressed.document.layer(other)?.style?.dropShadow == nil)
        #expect(pressed.document.globalLight.angle == 77)
        #expect(pressed.history.entries.count == 1)
    }

    /// A number field hands over its last value as it loses focus, which can be after the dialog has ended.
    @Test(arguments: [true, false])
    func layerStyleControlsChangeNothingAfterTheDialogEnds(ok: Bool) throws {
        let (session, id) = try styledSession()
        let editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: styleDefaults())
        editor.start()
        editor.setEnabled(.dropShadow, true)
        if ok { editor.commit() } else { editor.cancel() }
        let steps = session.history.entries.count
        let distance = session.document.layer(id)?.style?.dropShadow?.distance
        editor.effect(\.dropShadow, DropShadowEffect()).wrappedValue.distance = 300
        editor.light.angle = 10
        editor.blending.opacity = 20
        #expect(session.document.layer(id)?.style?.dropShadow?.distance == distance)
        #expect(session.document.layer(id)?.opacity == 1)
        #expect(session.history.entries.count == steps)
        expectNoUncommittedStyle(session, id)
    }

    @Test func layerStyleDismissedAfterItsLayerIsDeleted() async throws {
        let (session, id) = try styledSession()
        try await host(session) { window in
            try await openWithLiveEdits(session, id, in: window)
            session.perform("Delete Layer") { $0.layers.removeAll { $0.id == id } }
            try await type("60", over: "45", in: window) { session.document.globalLight.angle == 60 }
            session.activeDialog = nil
            await pump()
        }
        #expect(session.document.layer(id) == nil)
        #expect(session.document.globalLight == session.committedDocument.globalLight)
        #expect(session.history.entries.map(\.name) == ["Open", "Delete Layer"])
    }

    /// A commit while the dialog is open takes the live style with it. Dismissing then goes back to that commit, not to
    /// the values the dialog opened with.
    @Test func layerStyleDismissedAfterAnUnrelatedCommitKeepsTheCommit() async throws {
        let (session, id) = try styledSession()
        try await host(session) { window in
            try await openWithLiveEdits(session, id, in: window)
            session.perform("Rename Layer") { $0.updateLayer(id) { $0.name = "Renamed"; $0.opacity = 0.5 } }
            let committed = session.committedDocument
            try await type("60", over: "45", in: window) { session.document.globalLight.angle == 60 }
            session.activeDialog = nil
            await pump()
            #expect(session.document.layer(id)?.name == "Renamed")
            #expect(session.document.layer(id)?.opacity == 0.5)
            #expect(session.document.layer(id)?.style == committed.layer(id)?.style)
            #expect(session.document.globalLight == committed.globalLight)
        }
        #expect(session.history.entries.map(\.name) == ["Open", "Rename Layer"])
        expectNoUncommittedStyle(session, id)
    }

    /// However Global Light goes away, the document shows the last commit, or the light OK recorded.
    @Test(arguments: ["dismissed", "OK", "Cancel", "after a newer commit"])
    func globalLightLeavesNothingUncommitted(_ ending: String) async throws {
        let (session, id) = try styledSession()
        try await host(session) { window in
            session.activeDialog = .globalLight
            try await type("45", over: "77", in: window) { session.document.globalLight.angle == 45 }
            #expect(session.history.entries.count == 1)
            switch ending {
            case "OK": #expect(await press(.ok, in: window))
            case "Cancel": #expect(await press(.cancel, in: window))
            case "dismissed": session.activeDialog = nil
            default:
                session.setGlobalLight(newerLight, commit: "Newer Light")
                session.activeDialog = nil
            }
            await pump()
        }
        #expect(session.activeDialog == nil)
        expectNoUncommittedStyle(session, id)
        #expect(session.document.globalLight.angle == (ending == "OK" ? 45 : ending == "after a newer commit" ? 12 : 77))
        #expect(session.history.entries.dropFirst().map(\.name) == (ending == "OK" ? ["Global Light"] : ending == "after a newer commit" ? ["Newer Light"] : []))
    }

    /// The live edits end with the request, before SwiftUI takes the dialog off the screen, whether it is dismissed or
    /// another dialog replaces it.
    @Test(arguments: [nil, DialogRequest.canvasSize])
    func liveDialogEditsEndWithTheRequest(_ next: DialogRequest?) throws {
        let (session, id) = try styledSession()
        let committed = session.document
        session.activeDialog = .layerStyle(id)
        let editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: styleDefaults())
        editor.start()
        editor.setEnabled(.dropShadow, true)
        editor.light.angle = 45
        session.activeDialog = next
        #expect(session.document.layer(id)?.style == committed.layer(id)?.style)
        #expect(session.document.globalLight == committed.globalLight)

        session.activeDialog = .globalLight
        let light = GlobalLightEditor(session)
        light.light.angle = 45
        session.activeDialog = next
        #expect(session.document.globalLight == committed.globalLight)
        #expect(session.history.entries.count == 1)

        session.activeDialog = .globalLight
        let kept = GlobalLightEditor(session)
        kept.light.angle = 45
        kept.commit()
        session.activeDialog = next
        #expect(session.document.globalLight.angle == 45, "OK's light stays")
    }

    /// `onDisappear` can run after the next edit has started: that edit, committed or live, stays.
    @Test func lateLayerStyleDismissalLeavesNewerEditsAlone() throws {
        for commit in ["Newer", nil] {
            let (session, id) = try styledSession()
            let editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: styleDefaults())
            editor.start()
            editor.setEnabled(.dropShadow, true)
            editor.light.angle = 45
            editor.blending.opacity = 30
            var newer = LayerStyle()
            newer.satin = SatinEffect()
            session.setGlobalLight(newerLight, commit: nil)
            session.setLayerStyle(id, newer, commit: commit)
            editor.cancel()
            #expect(session.document.layer(id)?.style == newer)
            #expect(session.document.globalLight == newerLight)
            #expect(session.document.layer(id)?.opacity == (commit == nil ? 1 : 0.3), "its own live opacity goes back")
            #expect(session.history.entries.count == (commit == nil ? 1 : 2))
        }
    }

    @Test func layerStyleDismissedAfterItsSessionIsGone() throws {
        let editor: LayerStyleEditor
        weak var gone: EditorSession?
        do {
            let (session, id) = try styledSession()
            gone = session
            editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: styleDefaults())
            editor.start()
            editor.setEnabled(.dropShadow, true)
        }
        #expect(gone == nil)
        editor.cancel()
    }

    // MARK: Adjustments

    /// The request passes the gate in RGB and the document becomes CMYK before the dialog appears, as when a running
    /// conversion finishes in between.
    @Test func adjustmentDialogAsksTheGateWhenItAppears() async throws {
        let session = EditorSession(document: stripes(), name: "Levels", app: AppModel())
        let plates = Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        session.runAdjustment(.levels)
        try #require(session.activeDialog == .adjustment(.levels))
        session.perform("Convert to Profile") { $0 = plates }
        let reason = try #require(session.adjustmentReason(.levels))
        try await host(session) { window in
            let previewing = session.isPreviewing
            #expect(!previewing, "a refused adjustment starts no preview: \(reason)")
            let applied = await press(.ok, in: window)
            #expect(!applied, "OK is disabled")
            session.activeDialog = nil
            await pump()
        }
        #expect(session.history.entries.map(\.name) == ["Open", "Convert to Profile"])
    }

    private func waitForMaskPreview(_ session: EditorSession, after revision: UInt64) async throws -> LayerMask {
        _ = await eventually { session.document.activeLayer?.mask.map { $0.revision != revision } == true }
        return try #require((session.document.activeLayer?.mask).flatMap { $0.revision != revision ? $0 : nil },
                            "The mask previews a changed revision.")
    }

    @Test func filterPreviewChangesTheCanvasAndCancelAndOKFinishOnce() async throws {
        let session = MaskFilterWorkflowTests().makeSession()
        let before = try #require(session.document.activeLayer?.mask)
        let id = try #require(session.document.activeLayerID)
        let point = before.origin
        let original = session.compositeImage().pixel(point.x, point.y)
        session.runFilter(.gaussianBlur)
        try await host(session, appearance: .aqua) { window in
            let preview = try await waitForMaskPreview(session, after: before.revision)
            #expect(session.compositeImage().pixel(point.x, point.y) != original)
            #expect(session.layerRows.row(id)?.thumbnails.mask?.version == preview.revision)
            #expect(session.history.entries.count == 1)
            #expect(await press(.cancel, in: window))
            #expect(session.document.activeLayer?.mask?.revision == before.revision)
            #expect(session.compositeImage().pixel(point.x, point.y) == original)
            #expect(session.layerRows.row(id)?.thumbnails.mask?.version == before.revision)
            #expect(session.lastFilter == nil)

            session.runFilter(.gaussianBlur)
            let selected = try await waitForMaskPreview(session, after: before.revision)
            #expect(await press(.ok, in: window))
            #expect(session.history.entries.map(\.name) == ["Open", "Gaussian Blur"])
            #expect(session.document.activeLayer?.mask?.revision == selected.revision)
            #expect(session.lastFilter?.kind == .gaussianBlur)
            session.undo()
            #expect(session.document.activeLayer?.mask?.revision == before.revision)
            session.redo()
            #expect(session.document.activeLayer?.mask?.revision == selected.revision)
        }
    }

    @Test func nativeInkPosterizeDialogPreviewsTheMask() async throws {
        let session = try MaskFilterWorkflowTests().inkSession(.cmyk16)
        let before = try #require(session.document.activeLayer?.mask)
        let ink = session.document.activeLayer?.inkRaster?.sample(at: before.origin)
        session.runAdjustment(.posterize)
        try await host(session, appearance: .darkAqua) { window in
            _ = try await waitForMaskPreview(session, after: before.revision)
            #expect(session.document.activeLayer?.inkRaster?.sample(at: before.origin) == ink)
            #expect(await press(.cancel, in: window))
            #expect(session.document.activeLayer?.mask?.revision == before.revision)

            session.runAdjustment(.posterize)
            _ = try await waitForMaskPreview(session, after: before.revision)
            #expect(await press(.ok, in: window))
            #expect(session.history.entries.map(\.name) == ["Open", "Posterize"])
            #expect(session.document.activeLayer?.mask?.revision != before.revision)
            #expect(session.document.activeLayer?.inkRaster?.sample(at: before.origin) == ink)
        }
    }

    @Test func unchangedMaskPreviewAddsNoHistoryStep() async throws {
        let session = MaskFilterWorkflowTests().makeSession(word: false)
        let before = try #require(session.document.activeLayer?.mask)
        session.runAdjustment(.levels)
        try await host(session) { window in
            try #require(await eventually(within: 5, step: spin) { session.isPreviewing })
            try #require(send(.ok, to: window))
            // OK can finish asynchronously when the preview worker is still running.
            try #require(await eventually(within: 5, step: spin) { session.activeDialog == nil && !session.isPreviewing })
            #expect(session.history.entries.count == 1)
            #expect(session.document.activeLayer?.mask?.revision == before.revision)
        }
    }

    // MARK: New CMYK documents

    private func app(_ label: String, cmyk id: String?) -> AppModel {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make(label)), files: [])
        if let id { app.colorSettings.setProfileID(id, for: .cmyk) }
        return app
    }

    @Test(arguments: [BitDepth.eight, .sixteen], [false, true])
    func newCMYKDocumentsUseTheColorSettingsProfile(depth: BitDepth, catalogReady: Bool) async throws {
        let app = app("new-cmyk", cmyk: "included.fogra39")
        if catalogReady { await app.profileLibrary.ready() }
        // What New Document selects when it opens in CMYK.
        let choice = NewDocumentProfileChoice.valid(nil, library: app.profileLibrary, settings: app.colorSettings,
                                                    mode: .cmyk, depth: depth)
        try #require(choice == "included.fogra39")
        let chosen = try #require(app.profileLibrary.optionNow("included.fogra39")?.ink)
        try #require(try chosen.digest != CMYKProfile.generic().digest)
        let session = app.createDocument(NewDocumentSpec(size: Self.size, colorMode: .cmyk, bitDepth: depth))
        #expect(session.document.cmykProfile?.digest == chosen.digest)
        #expect(session.document.inkFormat == (depth == .sixteen ? .cmyk16 : .cmyk8))
    }

    /// Nothing chosen, or a press profile this Mac doesn't have.
    @Test(arguments: [nil, "press.fogra39"])
    func newCMYKDocumentsFallBackToTheGenericProfile(id: String?) async throws {
        let app = app("new-cmyk-fallback", cmyk: id)
        if let id {
            try #require(app.colorSettings.profileID(for: .cmyk) == id)
            try #require(app.profileLibrary.optionNow(id)?.ink == nil)
        }
        let session = app.createDocument(NewDocumentSpec(size: Self.size, colorMode: .cmyk))
        #expect(try session.document.cmykProfile?.digest == CMYKProfile.generic().digest)
    }
}
