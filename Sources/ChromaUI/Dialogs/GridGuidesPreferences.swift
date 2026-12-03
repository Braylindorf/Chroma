// Grid & Guides settings: gridline spacing and unit,
// subdivisions, grid style and color, guide style and color. App-wide, applied live (as macOS settings windows
// do), opened from View ▸ Grid & Guides… and the Properties panel's Rulers & Grids gear.
import AppKit
import ChromaCore
import SwiftUI

/// The settings window (one for the app).
@MainActor
enum GridGuidesPreferencesWindow {
    private static var window: NSWindow?

    static func show(_ prefs: CanvasPreferences = .shared) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: GridGuidesPreferencesView(prefs: prefs) { window?.performClose(nil) })
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.title = "Grid & Guides"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("chroma.gridGuidesSettings")
        if !w.setFrameUsingName("chroma.gridGuidesSettings") { w.center() }
        window = w
        w.makeKeyAndOrderFront(nil)
    }

    /// Whether the window is open (tests and walkthroughs).
    static var isOpen: Bool { window?.isVisible ?? false }

    static func close() { window?.close() }
}

struct GridGuidesPreferencesView: View {
    @Bindable var prefs: CanvasPreferences
    var onDone: () -> Void

    var body: some View {
        let unit = prefs.grid.spacingUnit
        VStack(alignment: .leading, spacing: Theme.space5) {
            Grid(alignment: .leading, horizontalSpacing: Theme.space3, verticalSpacing: Theme.space2) {
                header("Grid")
                GridRow {
                    label("Gridline every")
                    HStack(spacing: Theme.space2) {
                        NumericField(value: $prefs.grid.spacing, range: 0.01...100_000, precision: unit == .pixels ? 0 : 2,
                                     unit: unit.suffix, width: 84, accessibilityName: "Gridline every")
                        Picker("Gridline unit", selection: Binding(get: { prefs.grid.spacingUnit }, set: { prefs.grid.spacingUnit = $0 })) {
                            ForEach(LengthUnit.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
                GridRow {
                    label("Subdivisions")
                    NumericField(value: Binding(get: { Double(prefs.grid.subdivisions) },
                                                set: { prefs.grid.subdivisions = max(1, min(100, Int($0.rounded()))) }),
                                 range: 1...100, width: 84, accessibilityName: "Subdivisions")
                }
                GridRow {
                    label("Style")
                    Picker("Grid style", selection: $prefs.grid.style) {
                        ForEach(GridLineStyle.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                }
                GridRow {
                    label("Color")
                    ColorWell(label: "Grid color", color: $prefs.grid.color)
                }
                header("Guides").padding(.top, Theme.space3)
                GridRow {
                    label("Style")
                    Picker("Guide style", selection: $prefs.guides.style) {
                        ForEach(GuideLineStyle.allCases) { Text("\($0.label) Lines").tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                }
                GridRow {
                    label("Color")
                    ColorWell(label: "Guide color", color: $prefs.guides.color)
                }
            }
            HStack(spacing: Theme.space2) {
                Button("Restore Defaults") {
                    prefs.grid = .default
                    prefs.guides = .default
                }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .disabled(because: prefs.grid == .default && prefs.guides == .default ? "These are the default settings." : nil)
                Button("") { onDone() }.keyboardShortcut(.cancelAction).hidden().frame(width: 0)
                Spacer()
                Button("Done", action: onDone)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
            }
            Text("Changes apply to every window as you make them.")
                .font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
        .padding(Theme.space5)
        .frame(width: 340)
        .background(Theme.surface)
    }

    private func header(_ text: String) -> some View {
        Text(text).font(Theme.textHeading).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
            .gridCellColumns(2)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).fixedSize().gridColumnAlignment(.leading)
    }
}
