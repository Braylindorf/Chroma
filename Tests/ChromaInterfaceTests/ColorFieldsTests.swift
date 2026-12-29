import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct ColorFieldsTests {
    @Test(arguments: [RGBA.black, .white, RGBA(white: 0.3)])
    func hueAndSaturationSurviveUntilTheColorCanShowThem(_ start: RGBA) throws {
        let app = AppModel()
        app.foregroundColor = start
        let color = Binding(get: { app.foregroundColor }, set: { app.foregroundColor = $0 })
        let controls = HSBDraft(color: color) { hsb in
            VStack {
                HSBPicker(hsb: hsb, showsAlpha: false)
                ColorFields(color: color, hsb: hsb)
            }
        }
        let panel = HostedPanel(controls, size: CGSize(width: 320, height: 340), hasKeyboard: true)
        defer { panel.close() }
        try #require(panel.type("200", into: "Hue"))
        #expect(panel.slider("Hue")?.value == "200 degrees")
        try #require(panel.type("50", into: "Saturation"))
        try #require(panel.type("50", into: "Brightness"))
        #expect(app.foregroundColor == HSBA(h: 200, s: 0.5, b: 0.5).rgba)
        #expect(panel.field("Hue")?.value.hasPrefix("200") == true)
        app.foregroundColor = RGBA(r: 0, g: 1, b: 0)
        #expect(panel.wait { panel.field("Hue")?.value.hasPrefix("120") == true })
    }
}
