import ChromaCore
@testable import ChromaTestSupport
import Foundation
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct FillControlsTests {
    @Test func contentAwareShowsModeAndOpacity() {
        let session = makeSession()
        let store = PatternPresetStore(defaults: TestDefaults.make("content-aware-dialog"))
        let host = HostedPanel(FillDialog(contents: .contentAware, store: store).environment(session).environment(session.app)
            .environment(\.colorScheme, .light),
                               size: CGSize(width: 400, height: 340))
        defer { host.close() }
        #expect(host.wait { host.field("Opacity") != nil })
        #expect(showsMode(in: host))
        #expect(host.elements.contains { $0.label == "Sample All Layers" })
    }

    @Test func patternDialogUsesSelectedPresetAndScale() throws {
        let session = makeSession()
        let store = PatternPresetStore(defaults: TestDefaults.make("fill-dialog"))
        store.add(stripes)
        let host = HostedPanel(FillDialog(contents: .pattern, store: store).environment(session).environment(session.app),
                               size: CGSize(width: 400, height: 405), hasKeyboard: true)
        defer { host.close() }
        #expect(host.wait { host.field("Scale") != nil })
        #expect(host.elements.contains { $0.label == "Pattern" && $0.value == "Test stripes" })
        #expect(host.field("Opacity") != nil)
        #expect(showsMode(in: host))
        #expect(host.elements.contains { $0.label == "Preserve transparency" })
        #expect(host.type("50", into: "Scale"))
        #expect(host.press("OK"))
        let pixel = try #require(session.document.activeLayer?.raster?.pixel(atDocument: .init(x: 8, y: 8)))
        #expect(abs(pixel.x - 0.5) < 0.003)
        #expect(session.history.current.name == "Fill with Pattern")
    }

    @Test func patternPanelKeepsControlsAcrossHostsAndQuickFillUsesDefaults() throws {
        let session = makeSession()
        let store = PatternPresetStore(defaults: TestDefaults.make("patterns-panel"))
        for pattern in store.patterns { store.delete(id: pattern.id) }
        store.add(stripes)
        let host = HostedPanel(PatternsPanel(store: store).environment(session),
                               size: CGSize(width: WorkspaceLayout.minDockWidth, height: 320), hasKeyboard: true)
        #expect(host.wait { host.field("Scale") != nil })
        #expect(host.field("Opacity") != nil)
        #expect(showsMode(in: host))
        #expect(host.type("50", into: "Scale"))
        #expect(host.type("60", into: "Opacity"))
        host.close()
        let reopened = HostedPanel(PatternsPanel(store: store).environment(session).environment(\.colorScheme, .dark),
                                   size: CGSize(width: WorkspaceLayout.minDockWidth, height: 320), hasKeyboard: true)
        defer { reopened.close() }
        #expect(reopened.wait { reopened.field("Scale")?.value == "50 %" })
        #expect(reopened.field("Opacity")?.value == "60 %")
        #expect(reopened.press("Fill"))
        let point = IntPoint(x: 8, y: 8)
        let pixel = try #require(session.document.activeLayer?.raster?.pixel(atDocument: point))
        #expect(abs(pixel.x - 0.7) < 0.003)
        session.fillSelectionWithCurrentPattern(store: store)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point).x == 0)

        session.undo()
        session.undo()
        reopened.click("Test stripes, 2 by 1 pixels", count: 2)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == pixel)
        #expect(session.history.entries.count == 2)
    }

    @Test func aTransparencyLockTurnsPreserveTransparencyOn() throws {
        let session = makeSession()
        let id = try #require(session.document.activeLayerID)
        session.document.updateLayer(id) { $0.locks = .transparency }
        let host = HostedPanel(FillDialog(store: PatternPresetStore(defaults: TestDefaults.make("locked-fill"))).environment(session)
            .environment(session.app), size: CGSize(width: 400, height: 405))
        defer { host.close() }
        func toggle() -> HostedPanel.Element? { host.elements.first { $0.label == "Preserve transparency" } }
        #expect(host.wait { toggle()?.isEnabled == false })
        #expect(toggle()?.isChecked == true)
        #expect(toggle()?.help.contains("locked") == true)
    }

    @Test func patternDialogDisablesFillWithNoPresets() {
        let session = makeSession()
        let store = PatternPresetStore(defaults: TestDefaults.make("empty-patterns"))
        for pattern in store.patterns { store.delete(id: pattern.id) }
        let host = HostedPanel(FillDialog(contents: .pattern, store: store).environment(session).environment(session.app),
                               size: CGSize(width: 400, height: 420))
        defer { host.close() }
        #expect(host.wait { host.button("OK")?.isEnabled == false })
        #expect(host.shows("Problem: No pattern is available."))
        #expect(host.button("OK")?.help == "No pattern is available.")
    }

    private func showsMode(in host: HostedPanel) -> Bool {
        host.elements.contains { $0.role == .popUpButton && $0.label.contains("Blend mode")
            && $0.value == "Normal" && $0.help == "Blend mode" && $0.isEnabled }
    }

    private var stripes: ChromaCore.Pattern {
        ChromaCore.Pattern(name: "Test stripes", width: 2, height: 1, rgba8: Data([
            0, 0, 0, 255, 255, 255, 255, 255
        ]))
    }

    private func makeSession() -> EditorSession {
        let size = IntSize(width: 32, height: 32)
        var document = Document(size: size, background: .white)
        document.selection = Selection(rect: IntRect(x: 8, y: 8, width: 8, height: 8), canvas: size)
        let app = AppModel()
        let defaults = TestDefaults.make("fill-controls")
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Fill Controls", app: app, viewDefaults: defaults)
    }
}
