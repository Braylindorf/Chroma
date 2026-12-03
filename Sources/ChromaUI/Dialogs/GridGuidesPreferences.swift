// Settings ▸ Units & Grid: ruler and resolution units, gridline spacing and unit, subdivisions, grid style and color,
// guide style and color. App-wide, applied live. View ▸ Grid & Guides… and the Properties panel's Rulers & Grids gear
// open it too.
import ChromaCore
import SwiftUI

struct GridGuidesPreferencesView: View {
    @Bindable var prefs: CanvasPreferences

    var body: some View {
        let unit = prefs.grid.spacingUnit
        SettingsGrid {
            SettingsRow("Ruler unit") {
                Picker("Ruler unit", selection: $prefs.rulerUnit) {
                    ForEach(LengthUnit.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("The unit of the rulers and of sizes in the Properties panel")
            }
            SettingsRow("Resolution unit") {
                Picker("Resolution unit", selection: $prefs.resolutionUnit) {
                    ForEach(ResolutionUnit.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("How the Properties panel shows a document's resolution")
            }
            header("Grid")
            SettingsRow("Gridline every") {
                HStack(spacing: Theme.space2) {
                    NumericField(value: $prefs.grid.spacing, range: 0.01...100_000, precision: unit == .pixels ? 0 : 2,
                                 unit: unit.suffix, width: 84, accessibilityName: "Gridline every")
                        .help("The distance between gridlines")
                    Picker("Gridline unit", selection: Binding(get: { prefs.grid.spacingUnit }, set: { prefs.grid.spacingUnit = $0 })) {
                        ForEach(LengthUnit.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .help("The unit of the distance between gridlines")
                }
            }
            SettingsRow("Subdivisions") {
                NumericField(value: Binding(get: { Double(prefs.grid.subdivisions) },
                                            set: { prefs.grid.subdivisions = max(1, min(100, Int($0.rounded()))) }),
                             range: 1...100, width: 84, accessibilityName: "Subdivisions")
                    .help("How many parts the space between two gridlines is divided into")
            }
            SettingsRow("Style") {
                Picker("Grid style", selection: $prefs.grid.style) {
                    ForEach(GridLineStyle.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("How gridlines are drawn")
            }
            SettingsRow("Color") { ColorWell(label: "Grid color", color: $prefs.grid.color) }
            header("Guides")
            SettingsRow("Style") {
                Picker("Guide style", selection: $prefs.guides.style) {
                    ForEach(GuideLineStyle.allCases) { Text("\($0.label) Lines").tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("How guides are drawn")
            }
            SettingsRow("Color") { ColorWell(label: "Guide color", color: $prefs.guides.color) }
            SettingsRow("") {
                Button("Restore Grid & Guide Defaults") {
                    prefs.grid = .default
                    prefs.guides = .default
                }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .help("Puts the grid and guide settings back. The units stay.")
                .disabled(because: prefs.grid == .default && prefs.guides == .default ? "These are the default settings." : nil)
            }
            .padding(.top, Theme.space3)
        }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(Theme.textHeading).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
            .gridCellColumns(2).gridCellAnchor(.leading).padding(.top, Theme.space3)
    }
}
