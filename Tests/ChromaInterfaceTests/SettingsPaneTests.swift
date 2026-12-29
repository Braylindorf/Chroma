import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import PrismColorCore
import SwiftUI
import Testing

/// Each Settings pane as a person or an assistive app uses it.
@MainActor
@Suite(.serialized) struct SettingsPaneTests {
    private let size = CGSize(width: 480, height: 520)

    private func expectEveryControlExplainsItself(_ panel: HostedPanel, _ labels: [String]) {
        let operable: Set<NSAccessibility.Role> = [.button, .menuButton, .popUpButton, .checkBox, .textField]
        let controls = panel.elements.filter { operable.contains($0.role) && !$0.frame.isEmpty }
        #expect(controls.map(\.label) == labels, "the controls in reading order")
        for c in controls { #expect(!c.help.isEmpty, "\(c.role.rawValue) \(c.label)") }
    }
    private func checkBox(_ panel: HostedPanel, _ label: String) -> HostedPanel.Element? {
        panel.elements.first { $0.role == .checkBox && $0.label == label }
    }
    private func isOn(_ panel: HostedPanel, _ label: String) -> Bool? {
        (checkBox(panel, label)?.node.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? NSNumber)?.boolValue
    }
    private func press(_ e: HostedPanel.Element?) { _ = (e?.node as AnyObject?)?.accessibilityPerformPress?() }
    private func menu(_ panel: HostedPanel, _ label: String) -> HostedPanel.Element? {
        panel.elements.first { [.popUpButton, .menuButton].contains($0.role) && $0.label == label }
    }

    // MARK: General

    @Test func generalListsItsControlsInOrder() {
        let panel = HostedPanel(GeneralSettingsPane(prefs: GeneralPreferences()), size: size)
        defer { panel.close() }
        expectEveryControlExplainsItself(panel, ["Appearance", "Open documents", "New windows fill the screen", "History steps"])
    }

    @Test func fillingTheScreenCanBeTurnedOff() {
        let prefs = GeneralPreferences()
        let panel = HostedPanel(GeneralSettingsPane(prefs: prefs), size: size)
        defer { panel.close() }
        press(checkBox(panel, "New windows fill the screen"))
        #expect(panel.wait { !prefs.fillsScreen })
        #expect(panel.wait { isOn(panel, "New windows fill the screen") == false })
        prefs.fillsScreen = true
        #expect(panel.wait { isOn(panel, "New windows fill the screen") == true })
    }

    /// Typing 100 passes through 10, which would drop all but ten steps of every open document.
    @Test func historyStepsApplyOnlyWhenTheNumberIsFinished() throws {
        let prefs = GeneralPreferences()
        var applied: [Int] = []
        prefs.onHistoryLimitChange = { applied.append($0) }
        let panel = HostedPanel(GeneralSettingsPane(prefs: prefs), size: size)
        defer { panel.close() }
        let field = try #require((panel.field("History steps")?.node as? NSCell)?.controlView as? NSTextField)
        #expect(panel.wait { field.window != nil } && panel.window.makeFirstResponder(field))
        panel.settle()
        let editor = try #require(field.currentEditor() as? NSTextView)
        panel.settle()
        editor.selectAll(nil)
        for digit in ["1", "0", "0"] {
            editor.insertText(digit, replacementRange: editor.selectedRange())
            panel.settle()
        }
        #expect(field.stringValue == "100" && applied == [])
        panel.window.makeFirstResponder(nil)
        #expect(panel.wait { applied == [100] })
        #expect(panel.type("9000", into: "History steps"))
        #expect(panel.wait { prefs.historyLimit == 500 && panel.field("History steps")?.value.hasPrefix("500") == true })
        #expect(panel.type("3", into: "History steps"))
        #expect(panel.wait { prefs.historyLimit == 10 })
        #expect(panel.type("lots", into: "History steps"))
        #expect(prefs.historyLimit == 10 && applied == [100, 500, 10])
    }

    @Test func aForcedAppearanceIsShownAndSaysWhyItIsFixed() {
        let panel = HostedPanel(GeneralSettingsPane(prefs: GeneralPreferences(environment: ["CHROMA_APPEARANCE": "dark"])), size: size)
        defer { panel.close() }
        #expect(menu(panel, "Appearance")?.isEnabled == false && menu(panel, "Appearance")?.value == "Dark")
        #expect(menu(panel, "Open documents")?.isEnabled == true)
    }

    // MARK: Units & Grid

    @Test func unitsAndGridFollowsThePreferences() {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("units"))
        let panel = HostedPanel(GridGuidesPreferencesView(prefs: prefs), size: size)
        defer { panel.close() }
        expectEveryControlExplainsItself(panel, ["Ruler unit", "Resolution unit", "Gridline every", "Gridline unit", "Subdivisions",
                                                 "Grid style", "Grid color", "Guide style", "Guide color", "Restore Grid & Guide Defaults"])
        #expect(menu(panel, "Ruler unit")?.value == "Pixels")
        // As View ▸ Ruler Units and the Properties panel change them.
        prefs.rulerUnit = .picas
        prefs.resolutionUnit = .pixelsPerCentimeter
        #expect(panel.wait { menu(panel, "Ruler unit")?.value == "Picas" && menu(panel, "Resolution unit")?.value == "Pixels/Centimeter" })
        #expect(panel.type("7", into: "Subdivisions"))
        #expect(prefs.grid.subdivisions == 7)
        #expect(panel.wait { panel.button("Restore Grid & Guide Defaults")?.isEnabled == true })
        #expect(panel.press("Restore Grid & Guide Defaults"))
        #expect(prefs.grid == .default && prefs.guides == .default && prefs.rulerUnit == .picas)
    }

    // MARK: Performance

    @Test func theHUDSwitchFollowsTheMenuBothWays() {
        let defaults = TestDefaults.make("hud"), hud = PerformanceHUDSettings(defaults: defaults)
        let panel = HostedPanel(PerformanceSettingsPane(hud: hud), size: size)
        defer { panel.close() }
        expectEveryControlExplainsItself(panel, ["Show Performance HUD"])
        press(checkBox(panel, "Show Performance HUD"))
        #expect(panel.wait { hud.isVisible } && PerformanceHUDSettings(defaults: defaults).isVisible)
        hud.isVisible.toggle()
        #expect(panel.wait { isOn(panel, "Show Performance HUD") == false })
    }

    // MARK: Color

    @Test func colorShowsTheDefaultsAndOpensColorSettings() {
        let settings = ColorSettings(defaults: TestDefaults.make("color-pane"))
        var opened = 0
        let panel = HostedPanel(ColorSettingsPane(library: ProfileLibrary(settings: settings, files: [])) { opened += 1 }, size: size)
        defer { panel.close() }
        func fact(_ label: String) -> String? { panel.elements.first { $0.role == .staticText && $0.label == label }?.value }
        expectEveryControlExplainsItself(panel, ["Color Settings…"])
        #expect(fact("RGB")?.contains("sRGB") == true && fact("CMYK")?.isEmpty == false && fact("Gray")?.isEmpty == false)
        #expect(fact("Conversion") == "Relative Colorimetric, with black point compensation")
        settings.setProfileID("included.fogra39", for: .cmyk)
        settings.intent = .perceptual
        settings.compensateBlack = false
        #expect(panel.wait { fact("Conversion") == "Perceptual, without black point compensation" })
        #expect(fact("CMYK") == "ISO Coated v2 (basICColor)")
        #expect(panel.press("Color Settings…") && opened == 1)
    }
}
