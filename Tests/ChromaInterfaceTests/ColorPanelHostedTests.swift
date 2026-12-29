import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The Color panel used from outside: what a person finds in it, types and presses.
@MainActor
@Suite(.serialized) struct ColorPanelHostedTests {
    private func session(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight) throws -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("color-panel")), files: [])
        let profile: WorkingColorProfile = mode == .grayscale ? .genericGray() : .sRGB
        let spec = NewDocumentSpec(name: "Color", size: IntSize(width: 32, height: 32), resolution: 72, workingProfile: profile,
                                   background: .white, colorMode: mode, bitDepth: depth, pixelAspectRatio: .square)
        return mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
    }

    private func host(_ session: EditorSession, _ size: CGSize = CGSize(width: 322, height: 260)) -> HostedPanel {
        HostedPanel(ColorPanel().environment(session).environment(session.app), size: size)
    }

    @Test func theModeMenuNamesTheViewAndSaysWhatItDoes() throws {
        let panel = host(try session())
        defer { panel.close() }
        let menu = try #require(panel.elements.first { $0.label == "Color mode" })
        #expect(menu.isEnabled && !menu.help.isEmpty)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .cmyk, .lab]) func hexIsOfferedWhereTheNumbersAreEightBitColors(_ mode: ColorMode) throws {
        let panel = host(try session(mode))
        defer { panel.close() }
        #expect((panel.field("Hex") != nil) == [.rgb, .grayscale].contains(mode))
    }

    @Test func hexChangesOnlyTheChipBeingEdited() throws {
        let s = try session()
        s.app.foregroundColor = RGBA(r: 0.1, g: 0.2, b: 0.3)
        s.app.backgroundColor = RGBA(r: 0.7, g: 0.5001, b: 0.3)
        let panel = host(s), front = s.app.foregroundColor
        defer { panel.close() }
        #expect(panel.press("Background color"))
        #expect(panel.wait { panel.field("Hex")?.value == s.app.backgroundColor.hex })
        // Passing through the field changes nothing, not even by rounding the color to its six digits.
        let back = s.app.backgroundColor
        #expect(panel.type(nil, into: "Hex"))
        #expect(s.app.backgroundColor == back)
        #expect(panel.type("2F63C7", into: "Hex"))
        #expect(s.app.backgroundColor == RGBA(hex: "2F63C7") && s.app.foregroundColor == front)
        #expect(panel.press("Foreground color"))
        #expect(panel.wait { panel.field("Hex")?.value == front.hex })
        #expect(panel.type("nonsense", into: "Hex"))
        #expect(s.app.foregroundColor == front)
    }

    /// A color joins the row when it is painted with, and pressing it there paints with it again.
    @Test func aPaintedColorCanBeUsedAgain() throws {
        let s = try session()
        let panel = host(s)
        defer { panel.close() }
        #expect(panel.type("2F63C7", into: "Hex"))
        #expect(panel.button("Recent color #2F63C7") == nil, "picking a color is not using it")
        s.setActiveTool(.pencil)
        let point = ToolEvent(location: CGPoint(x: 8.5, y: 8.5))
        s.activeTool.mouseDown(point, s)
        s.activeTool.mouseUp(point, s)
        s.endPendingToolEdits()
        #expect(panel.wait { panel.button("Recent color #2F63C7") != nil })
        let chip = try #require(panel.button("Recent color #2F63C7"))
        #expect(chip.isEnabled && !chip.help.isEmpty)
        s.app.foregroundColor = .black
        #expect(panel.press("Background color"))
        #expect(panel.press("Recent color #2F63C7"))
        #expect(s.app.backgroundColor.hex == "2F63C7" && s.app.foregroundColor == .black, "it sets the chip being edited")
    }

    @Test func everyControlExplainsItself() throws {
        let panel = host(try session())
        defer { panel.close() }
        let operable: Set<NSAccessibility.Role> = [.button, .menuButton, .popUpButton, .slider, .incrementor]
        let controls = panel.elements.filter { operable.contains($0.role) || ["Hue", "Saturation and brightness"].contains($0.label) }
        #expect(controls.count >= 7)
        for control in controls { #expect(!control.help.isEmpty && !control.label.isEmpty, "\(control.role.rawValue) \(control.label)") }
    }
}
