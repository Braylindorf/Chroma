// Edit ▸ Assign Profile… and Edit ▸ Convert to Profile… for RGB, Grayscale and CMYK documents. Both list every
// catalog profile through `ProfilePicker`, gated by `ProfileGate` for this document; OK runs the session's
// dispatch, which checks the live document again. Convert offers the intent and black point compensation with
// Color Settings' choices preselected, and can change the mode. The conversion runs after the sheet closes, with
// progress and Cancel in the status bar.
import ChromaCore
import PrismColorCatalog
import PrismColorCore
import SwiftUI

struct ProfileDialog: View {
    let convert: Bool
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var selection: String?
    @State private var intent: RenderingIntent = .relativeColorimetric
    @State private var compensateBlack = true
    @State private var preparedSelection = false

    private static let labelWidth: CGFloat = 96

    var body: some View {
        let facts = session.layerRows.document.profile
        let subject = facts.subject
        let library = app.profileLibrary
        let models = Self.models(for: facts.mode, convert: convert)
        let option = selection.flatMap { library.option($0) }
        let verdict = option.map { ProfileGate.decide($0, action: convert ? .convert : .assign, subject: subject) }
        DialogFrame(title: convert ? "Convert to Profile" : "Assign Profile", okTitle: convert ? "Convert" : "Assign",
                    okDisabledReason: okReason(option, verdict: verdict, subject: subject), width: 480,
                    onOK: { apply() }, onCancel: { close() }) {
            Text(convert
                 ? "Keeps how the image looks and changes its color numbers to suit the destination profile."
                 : "Keeps every color number and changes how they look. Use it when a file has the wrong profile or none.")
                .font(Theme.textBody).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Theme.space2) {
                row("Current") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(facts.label.isEmpty ? "None" : facts.label).font(Theme.textBody).foregroundStyle(Theme.fg)
                            .lineLimit(1).truncationMode(.middle)
                        if let note = facts.note {
                            Text(note).font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Current profile, \(facts.label)")
                }
                row(convert ? "Destination" : "Profile") {
                    ProfilePicker(label: convert ? "Destination profile" : "Profile to assign", library: library,
                                  models: models, action: convert ? .convert : .assign, subject: subject,
                                  selection: $selection)
                }
                if convert, let option, verdict?.isAllowed == true,
                   let (mode, depth) = ProfileGate.destination(option.model, action: .convert, subject: subject),
                   mode != facts.mode || depth != facts.depth {
                    row("") {
                        Label("Changes the document to \(mode.displayName), \(depth.displayName.lowercased()).", systemImage: "info.circle")
                            .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                }
                if let verdict, let detail = verdict.detail { row("") { InlineError(text: detail) } }
                else if let option, ProfileGate.isCurrent(option, subject: subject) {
                    row("") {
                        Text("The document is already in this profile.").font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                }
            }
            if convert {
                Rectangle().fill(Theme.line).frame(height: 1)
                VStack(alignment: .leading, spacing: Theme.space2) {
                    row("Intent") {
                        Picker("Rendering intent", selection: $intent) {
                            ForEach(RenderingIntent.allCases, id: \.self) { Text(ColorSettings.title($0)).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                        .help(ColorSettings.help(intent))
                    }
                    row("") {
                        Toggle("Use Black Point Compensation", isOn: $compensateBlack)
                            .help("Maps the darkest black of one profile to the darkest black of the other, so shadow detail survives.")
                    }
                    row("") {
                        Text(ColorSettings.help(intent)).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onAppear {
            library.load()
            intent = app.colorSettings.intent
            compensateBlack = app.colorSettings.compensateBlack
            prepareSelection()
        }
        .onChange(of: library.isReady) { _, _ in prepareSelection() }
    }

    /// Assign starts on the current profile; Convert on the Color Settings profile for this mode.
    private func prepareSelection() {
        guard !preparedSelection, app.profileLibrary.isReady else { return }
        preparedSelection = true
        let facts = session.layerRows.document.profile
        let library = app.profileLibrary
        if convert, let model = ProfileGate.model(for: facts.mode) {
            let id = app.colorSettings.profileID(for: model)
            let linear = facts.depth == .thirtyTwo ? (try? ProfileCatalog.entry(id: id)?.linearVariant())??.id : nil
            selection = linear ?? id
        } else {
            selection = facts.digest.flatMap { library.option(digest: $0)?.id }
        }
    }

    static func models(for mode: ColorMode, convert: Bool) -> [ProfileColorModel] {
        guard let own = ProfileGate.model(for: mode) else { return [] }
        return convert ? [own] + [ProfileColorModel.rgb, .gray, .cmyk].filter { $0 != own } : [own]
    }

    private func okReason(_ option: ProfileOption?, verdict: ProfileVerdict?, subject: ProfileSubject) -> String? {
        if let reason = ProfileGate.unmanagedReason(subject) { return reason }
        guard let option, let verdict else { return "Choose a profile." }
        if let detail = verdict.detail { return detail }
        if ProfileGate.isCurrent(option, subject: subject) { return "The document is already in this profile." }
        return nil
    }

    /// Reads the selection when OK is pressed: a keyboard shortcut can keep the action it was first given, so
    /// the action must not carry the profile that was selected when the dialog drew.
    private func apply() {
        guard let option = selection.flatMap({ app.profileLibrary.option($0) }) else { return }
        close()
        if convert {
            session.convertProfile(option, settings: InkConversionSettings(intent: intent, compensateBlack: compensateBlack))
        } else {
            session.assignProfile(option)
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: Self.labelWidth, alignment: .leading)
                .accessibilityHidden(label.isEmpty)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
