// Edit ▸ Color Settings… (⇧⌘K): the app-wide working profile for RGB, CMYK and Grayscale, and the default
// conversion options. Applied as soon as they change, as macOS settings windows do. Stored in `ColorSettings`.
import AppKit
import ChromaCore
import PrismColorCatalog
import PrismColorCore
import SwiftUI

@MainActor
enum ColorSettingsWindow {
    private static var window: NSWindow?

    static func show(_ app: AppModel = .shared) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            return
        }
        app.profileLibrary.load()
        let host = NSHostingController(rootView: ColorSettingsView(library: app.profileLibrary) { window?.performClose(nil) })
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.title = "Color Settings"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("chroma.colorSettingsWindow")
        if !w.setFrameUsingName("chroma.colorSettingsWindow") { w.center() }
        window = w
        w.makeKeyAndOrderFront(nil)
    }

    /// Whether the window is open (tests and walkthroughs).
    static var isOpen: Bool { window?.isVisible ?? false }

    static func close() { window?.close() }
}

struct ColorSettingsView: View {
    let library: ProfileLibrary
    var onDone: () -> Void
    private var settings: ColorSettings { library.settings }
    private static let labelWidth: CGFloat = 96
    private static let pickerWidth: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space5) {
            VStack(alignment: .leading, spacing: Theme.space2) {
                header("Working Profiles")
                Text("New documents start in these profiles. Mode changes convert into them, and files without a profile are read with them.")
                    .font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                profileRow("RGB", .rgb, .rgb)
                profileRow("CMYK", .cmyk, .cmyk)
                profileRow("Gray", .gray, .grayscale)
                Text("At 32 bits, RGB documents use the linear-light version of the RGB profile.")
                    .font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: Theme.space2) {
                header("Conversion Options")
                row("Intent") {
                    Picker("Rendering intent", selection: Binding(get: { settings.intent }, set: { settings.intent = $0 })) {
                        ForEach(RenderingIntent.allCases, id: \.self) { Text(ColorSettings.title($0)).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .help(ColorSettings.help(settings.intent))
                }
                row("") {
                    Toggle("Use Black Point Compensation", isOn: Binding(get: { settings.compensateBlack }, set: { settings.compensateBlack = $0 }))
                        .help("Maps the darkest black of one profile to the darkest black of the other, so shadow detail survives.")
                }
                row("") {
                    Text(ColorSettings.help(settings.intent)).font(Theme.textLabel).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !settings.locatedFiles.isEmpty { locatedFiles }
            HStack(spacing: Theme.space2) {
                Button("Restore Defaults") { settings.resetToDefaults() }
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .help("sRGB, Generic CMYK and Generic Gray Gamma 2.2; Relative Colorimetric with Black Point Compensation")
                Spacer()
                Button("Done", action: onDone)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { onDone() }.keyboardShortcut(.cancelAction).hidden().frame(width: 0)
            }
        }
        .padding(Theme.space5)
        .frame(width: 480)
        .background(Theme.surface)
        .onAppear { library.load() }
    }

    private var locatedFiles: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            header("Located Profile Files")
            ForEach(settings.locatedFiles.keys.sorted(), id: \.self) { id in
                let file = settings.locatedFiles[id]
                let option = library.option(id)
                HStack(spacing: Theme.space2) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(option?.name ?? ProfileCatalog.entry(id: id)?.commonName ?? id).font(Theme.textBody).foregroundStyle(Theme.fg)
                        Text(file?.path ?? "").font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .lineLimit(1).truncationMode(.middle)
                        if let problem = option?.rememberedFileProblem {
                            InlineError(text: problem.components(separatedBy: ":").first ?? problem)
                        }
                    }
                    Spacer()
                    Button("Forget") { settings.forgetFile(for: id); library.reload() }
                        .buttonStyle(ChromaButtonStyle(.ghost))
                        .help("Stop using this file. You can locate it again from any profile list.")
                        .accessibilityLabel("Forget the file for \(option?.name ?? id)")
                }
            }
        }
    }

    private func profileRow(_ label: String, _ model: ProfileColorModel, _ mode: ColorMode) -> some View {
        row(label) {
            ProfilePicker(label: "\(label) working profile", library: library, models: [model],
                          action: .create(mode, .eight), subject: ProfileSubject(mode: mode, depth: .eight),
                          selection: Binding(get: { settings.profileID(for: model) },
                                             set: { if let id = $0 { settings.setProfileID(id, for: model) } }),
                          width: Self.pickerWidth, allowsFiles: false)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: Self.labelWidth, alignment: .leading)
                .accessibilityHidden(label.isEmpty)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: Theme.hitMin)
    }
}
