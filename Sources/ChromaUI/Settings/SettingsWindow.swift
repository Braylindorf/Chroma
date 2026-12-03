// Chroma ▸ Settings… (⌘,): the app-wide preferences in one native window. Changes apply as they are made.
// Units & Grid is in GridGuidesPreferences.swift; Color Settings keeps its own window.
import AppKit
import ChromaCore
import PrismColorCatalog
import PrismColorCore
import SwiftUI

enum SettingsPane: String, CaseIterable {
    case general, unitsAndGrid, performance, color
    var title: String {
        switch self {
        case .general: "General"; case .unitsAndGrid: "Units & Grid"; case .performance: "Performance"; case .color: "Color"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"; case .unitsAndGrid: "ruler"; case .performance: "gauge.with.dots.needle.50percent"
        case .color: "paintpalette"
        }
    }
}

struct SettingsScene: Scene {
    @Bindable var app: AppModel

    var body: some Scene {
        Settings {
            TabView(selection: $app.settingsPane) {
                tab(.general) { GeneralSettingsPane(prefs: app.preferences) }
                tab(.unitsAndGrid) { GridGuidesPreferencesView(prefs: .shared) }
                tab(.performance) { PerformanceSettingsPane(hud: .shared) }
                tab(.color) { ColorSettingsPane(library: app.profileLibrary) { ColorSettingsWindow.show(app) } }
            }
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }

    private func tab(_ pane: SettingsPane, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .modifier(ClosesOnEscape())
            .tabItem { Label(pane.title, systemImage: pane.symbol) }
            .tag(pane)
    }
}

private struct ClosesOnEscape: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        let close = { dismiss() }
        content
            .environment(\.numericFieldEscape, close)
            .background { Button("", action: close).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }
}

// MARK: - Layout shared by the panes

/// A pane: labels in one column, controls in the other.
struct SettingsGrid<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: Theme.space3, verticalSpacing: Theme.space2) { content }
            .padding(Theme.space5)
            .frame(width: 440, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsRow<Content: View>: View {
    var label: String
    @ViewBuilder var content: Content
    init(_ label: String, @ViewBuilder content: () -> Content) { self.label = label; self.content = content() }
    var body: some View {
        GridRow {
            // The control says the same name itself.
            Text(label).font(Theme.textBody).foregroundStyle(Theme.muted).lineLimit(1).fixedSize()
                .gridColumnAlignment(.trailing).accessibilityHidden(true)
            content.frame(minHeight: Theme.hitMin)
        }
    }
}

/// A short line under a control.
struct SettingsNote: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        GridRow {
            Text("").accessibilityHidden(true)
            Text(text).font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Panes

struct GeneralSettingsPane: View {
    @Bindable var prefs: GeneralPreferences

    var body: some View {
        SettingsGrid {
            SettingsRow("Appearance") {
                Picker("Appearance", selection: Binding(get: { prefs.appearance }, set: { prefs.setAppearance($0) })) {
                    ForEach(AppearanceChoice.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("How every Chroma window looks. System follows macOS.")
                .disabled(because: prefs.appearanceReason)
            }
            SettingsRow("Open documents") {
                Picker("Open documents", selection: $prefs.opensDocumentsAsTabs) {
                    Text("In tabs").tag(true)
                    Text("In separate windows").tag(false)
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .help("Where the next document you open or create goes")
            }
            SettingsRow("") {
                Toggle("New windows fill the screen", isOn: $prefs.fillsScreen)
                    .help("A document opened as a tab keeps the size of its window.")
            }
            SettingsRow("History steps") {
                NumericField(value: Binding(get: { Double(prefs.historyLimit) }, set: { prefs.setHistoryLimit(Int($0)) }),
                             range: Double(GeneralPreferences.historyLimits.lowerBound)...Double(GeneralPreferences.historyLimits.upperBound),
                             width: 84, appliesWhileTyping: false, accessibilityName: "History steps")
                    .help("How many steps each document keeps in the History panel, from 10 to 500")
            }
            SettingsNote("A lower number removes the oldest steps of open documents at once.")
        }
    }
}

struct PerformanceSettingsPane: View {
    @Bindable var hud: PerformanceHUDSettings

    var body: some View {
        SettingsGrid {
            SettingsRow("Canvas") {
                Toggle("Show Performance HUD", isOn: $hud.isVisible)
                    .help("Also in the View menu")
            }
            SettingsNote("Frame rate, main thread load, input delay and memory use, in the corner of the canvas.")
        }
    }
}

struct ColorSettingsPane: View {
    let library: ProfileLibrary
    var open: () -> Void
    private var settings: ColorSettings { library.settings }

    var body: some View {
        SettingsGrid {
            fact("RGB", name(.rgb))
            fact("CMYK", name(.cmyk))
            fact("Gray", name(.gray))
            fact("Conversion", ColorSettings.title(settings.intent)
                + (settings.compensateBlack ? ", with black point compensation" : ", without black point compensation"))
            SettingsNote("New documents start in these profiles, and files without a profile are read with them.")
            SettingsRow("") {
                Button("Color Settings…", action: open)
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .help("Choose the default profiles and conversion options (⇧⌘K)")
            }
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).font(Theme.textBody).foregroundStyle(Theme.muted).gridColumnAlignment(.trailing).accessibilityHidden(true)
            Text(value).font(Theme.textBody).foregroundStyle(Theme.fg).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .factElement(label, value: value)
        }
    }

    private func name(_ model: ProfileColorModel) -> String {
        let id = settings.profileID(for: model)
        return library.optionNow(id)?.name ?? ProfileCatalog.entry(id: id)?.commonName ?? id
    }
}
