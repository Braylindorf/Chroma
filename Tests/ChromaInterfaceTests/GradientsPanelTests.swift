import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct GradientsPanelTests {
    @Test func changingTheToolReplacesTheLastClickedPreset() throws {
        let app = AppModel()
        let panel = HostedPanel(GradientsPanel().environment(app), size: CGSize(width: 320, height: 340))
        defer { panel.close() }
        try #require(panel.wait { panel.button("Sunset") != nil })
        try #require(panel.press("Sunset"))
        try #require(app.toolOptions.paint.customGradient.name == "Sunset")
        #expect(panel.shows("Sunset"))
        app.toolOptions.paint.gradientPreset = .foregroundToBackground
        panel.settle()
        #expect(panel.shows("Foreground to Background"))
        #expect(panel.button("Delete selected gradient")?.isEnabled == false)
        app.toolOptions.paint.gradientPreset = .custom
        app.toolOptions.paint.customGradient = .twoColor(.black, .white, name: "Unsaved")
        panel.settle()
        #expect(panel.shows("Unsaved"))
        #expect(panel.button("Delete selected gradient")?.isEnabled == false)
    }
}
