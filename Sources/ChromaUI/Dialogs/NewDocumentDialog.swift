// File ▸ New: a template gallery (saved templates and built-in categories) beside the new document's settings.
// Picking a tile fills the settings; editing a value by hand leaves the template, and a tile stays highlighted
// only while the settings still match it. Double-click a tile to create right away.
import ChromaCore
import PrismColorCatalog
import PrismColorCore
import SwiftUI

struct NewDocumentDialog: View {
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @AppStorage("chroma.newDocument.category") private var storedCategory = ""
    @AppStorage("chroma.newDocument.unit") private var storedUnit = LengthUnit.pixels.rawValue
    @AppStorage("chroma.newDocument.resolutionUnit") private var storedResolutionUnit = ResolutionUnit.pixelsPerInch.rawValue
    private let templates = DocumentTemplates.shared
    /// A template to start from (applied once when the sheet appears); nil starts from the defaults.
    var startingTemplate: DocumentTemplate? = nil
    /// Whether `startingTemplate` is applied in full like a saved one (mode, profile, background), not just its size.
    var startingTemplateIsSaved = false
    @State private var appliedStartingTemplate = false

    @State private var name = "Untitled-1"
    /// The size in fractional pixels at `resolution`, so 210 mm reads back as 210 mm. Whole pixels on Create.
    @State private var width = 1920.0
    @State private var height = 1080.0
    /// Always pixels per inch; `resolutionUnit` only changes how it's shown.
    @State private var resolution = 72.0
    @State private var colorMode: ColorMode = .rgb
    @State private var bitDepth: BitDepth = .eight
    @State private var creationError: String?
    /// The chosen profile (a catalog entry ID, or a template's own profile listed under Other Files). Nil until
    /// the dialog appears, then always one the gate allows for the mode and depth.
    @State private var profileID: String?
    @State private var pixelAspectRatio: PixelAspectRatio = .square
    @State private var background: NewDocumentBackground = .white
    @State private var customBackground: RGBA = .white
    @State private var savingTemplate = false
    @State private var templateName = ""
    @State private var renamingID: UUID?
    @State private var renameText = ""

    /// The sheet's size. The start window is sized to hold it.
    static let size = CGSize(width: 900, height: 600)
    private static let detailsWidth: CGFloat = 300
    private static let labelWidth: CGFloat = 84
    /// Every settings control is this wide, so the column reads as one aligned edge.
    private static let controlWidth: CGFloat = detailsWidth - Theme.space4 * 2 - labelWidth - Theme.space2
    /// The small menu beside a field (resolution unit, bit depth).
    private static let sideMenuWidth: CGFloat = 76
    private static let colorWellWidth: CGFloat = 44

    private var category: TemplateCategory {
        TemplateCategory(rawValue: storedCategory) ?? (templates.saved.isEmpty ? .web : .saved)
    }
    private var unit: LengthUnit {
        let u = LengthUnit(rawValue: storedUnit) ?? .pixels
        return u == .percent ? .pixels : u
    }
    private var resolutionUnit: ResolutionUnit { ResolutionUnit(rawValue: storedResolutionUnit) ?? .pixelsPerInch }
    private var items: [DocumentTemplate] { category == .saved ? templates.saved : category.builtIns }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var library: ProfileLibrary { app.profileLibrary }
    private var profileAction: ProfileAction { .create(colorMode, bitDepth) }
    private var profileSubject: ProfileSubject { ProfileSubject(mode: colorMode, depth: bitDepth) }
    /// The chosen profile when this mode uses one.
    private var selectedProfile: ProfileOption? {
        guard Self.profileUnavailableReason(colorMode, depth: bitDepth) == nil, let id = profileID,
              let option = library.optionNow(id), ProfileGate.mode(for: option.model) == colorMode else { return nil }
        return option
    }
    /// The RGB or gray profile the document gets (sRGB carries 32-bit Grayscale, Bitmap and Lab).
    private var workingProfile: WorkingColorProfile {
        guard colorMode == .rgb || colorMode == .grayscale else { return .sRGB }
        return selectedProfile?.working ?? (colorMode == .grayscale && bitDepth != .thirtyTwo ? .genericGray() : .sRGB)
    }
    /// Why Create is off because of the profile, if it is.
    private var profileProblem: String? {
        guard Self.profileUnavailableReason(colorMode, depth: bitDepth) == nil else { return nil }
        guard let option = selectedProfile else { return library.isReady ? "Choose a color profile." : nil }
        return ProfileGate.decide(option, action: profileAction, subject: profileSubject).detail
    }

    /// The settings as a template (Save as Template, footer summary, matching).
    private var current: DocumentTemplate {
        var template = DocumentTemplate(name: trimmedName, exactWidth: width, exactHeight: height, resolution: resolution, unit: unit,
                         resolutionUnit: resolutionUnit, colorMode: colorMode, bitDepth: bitDepth,
                         pixelAspectRatio: pixelAspectRatio, background: background, customBackground: customBackground)
        template.workingProfile = workingProfile
        template.inkICC = colorMode == .cmyk ? selectedProfile?.ink?.bytes : nil
        return template
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                sidebar.frame(width: 172).frame(maxHeight: .infinity)
                Rectangle().fill(Theme.line).frame(width: 1)
                gallery.frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(Theme.line).frame(width: 1)
                details.frame(width: Self.detailsWidth)
            }
            .frame(maxHeight: .infinity)
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.surface)
        .ignoresSafeArea()
        .alert("Unable to create document", isPresented: Binding(get: { creationError != nil }, set: { if !$0 { creationError = nil } })) {
            Button("OK") { creationError = nil }
        } message: { Text(creationError ?? "") }
        .onAppear {
            library.load()
            if profileID == nil { profileID = app.colorSettings.profileID(for: .rgb) }
            if !appliedStartingTemplate, let t = startingTemplate {
                appliedStartingTemplate = true
                apply(t, saved: startingTemplateIsSaved)
            }
            ensureValidProfile()
        }
        .onChange(of: library.isReady) { _, _ in rematchTemplateProfile(); ensureValidProfile() }
        .onChange(of: colorMode) { _, _ in ensureValidProfile() }
        .onChange(of: bitDepth) { old, new in
            // Leaving 32 bits returns to the encoded profile the linear-light one was chosen for.
            if old == .thirtyTwo, new != .thirtyTwo, let id = profileID, id.hasSuffix(".linear") {
                profileID = String(id.dropLast(".linear".count))
            }
            ensureValidProfile()
        }
    }

    // MARK: Header and footer

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("New Document").font(Theme.textTitle).foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            Text("Start from a template, or set your own size on the right.")
                .font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.space5)
        .padding(.vertical, Theme.space4)
    }

    private var footer: some View {
        let summary = NewDocumentSummary(current)
        return HStack(spacing: Theme.space2) {
            Image(systemName: "info.circle").foregroundStyle(Theme.muted)
            Text(verbatim: summary.text)
                .font(Theme.textLabel).foregroundStyle(Theme.muted).monospacedDigit()
                .lineLimit(1).truncationMode(.middle)
                .accessibilityLabel(summary.spoken)
            Spacer()
            Button("Cancel") { close() }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)
            Button("Create", action: create)
                .buttonStyle(ChromaButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(because: trimmedName.isEmpty ? "Name the document first." : profileProblem)
        }
        .padding(.horizontal, Theme.space5)
        .padding(.vertical, Theme.space3)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(TemplateCategory.allCases) { c in
                    CategoryRow(category: c, count: c == .saved ? templates.saved.count : nil, isSelected: c == category) {
                        storedCategory = c.rawValue
                    }
                    if c == .saved {
                        Rectangle().fill(Theme.line).frame(height: 1)
                            .padding(.vertical, Theme.space2).padding(.horizontal, Theme.space2)
                    }
                }
            }
            .padding(Theme.space2)
        }
        .background(Theme.bg)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Template categories")
    }

    // MARK: Gallery

    private var gallery: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
                Text(category.title).font(Theme.textHeading).foregroundStyle(Theme.fg)
                    .accessibilityAddTraits(.isHeader)
                if !items.isEmpty {
                    Text(category == .saved ? "\(items.count) saved" : "\(items.count) templates")
                        .font(Theme.textLabel).foregroundStyle(Theme.muted)
                }
                Spacer()
            }
            .padding(.horizontal, Theme.space4)
            .padding(.top, Theme.space4)
            .padding(.bottom, Theme.space3)
            if items.isEmpty {
                savedEmptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 168), spacing: Theme.space2)],
                              alignment: .leading, spacing: Theme.space2) {
                        ForEach(items) { t in tile(t) }
                    }
                    .padding(.horizontal, Theme.space3)
                    .padding(.bottom, Theme.space3)
                }
            }
        }
        .background(Theme.surface)
    }

    private func tile(_ t: DocumentTemplate) -> some View {
        let saved = category == .saved
        return TemplateTile(
            template: t, isSaved: saved, isSelected: matches(t, saved: saved),
            select: { apply(t, saved: saved) },
            create: { apply(t, saved: saved); create() },
            rename: { renameText = t.name; renamingID = t.id },
            delete: { templates.remove(t.id) }
        )
        .popover(isPresented: Binding(get: { renamingID == t.id }, set: { if !$0 { renamingID = nil } }), arrowEdge: .bottom) {
            NamePrompt(title: "Rename Template", fieldLabel: "Template name", text: $renameText, actionTitle: "Rename",
                       note: nil, onCancel: { renamingID = nil }) {
                templates.rename(t.id, to: renameText)
                renamingID = nil
            }
        }
    }

    private var savedEmptyState: some View {
        VStack(spacing: Theme.space3) {
            Image(systemName: "bookmark").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.muted)
            Text("No saved templates yet").font(Theme.textHeading).foregroundStyle(Theme.fg)
            Text("Set up a document on the right, then choose Save as Template to keep it here for next time.")
                .font(Theme.textBody).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.space4)
    }

    // MARK: Details

    private var details: some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Document").font(Theme.textLabel).foregroundStyle(Theme.muted)
                Text(currentTemplateName ?? "Custom").font(Theme.textHeading).foregroundStyle(Theme.fg)
                    .lineLimit(1).truncationMode(.tail)
            }
            .padding(.bottom, Theme.space1)

            row("Name") {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).labelsHidden().frame(width: Self.controlWidth)
            }
            sizeRow("Width", $width)
            sizeRow("Height", $height)
            row("Units") {
                Picker("Units", selection: Binding(get: { unit }, set: { storedUnit = $0.rawValue })) {
                    ForEach(LengthUnit.documentUnits) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible).frame(width: Self.controlWidth)
            }
            row("Orientation") {
                HStack(spacing: Theme.space1) {
                    orientationButton(portrait: true)
                    orientationButton(portrait: false)
                }
            }
            resolutionRow

            Rectangle().fill(Theme.line).frame(height: 1).padding(.vertical, Theme.space1)

            colorModeRow
            profileRow
            row("Pixel aspect") {
                Picker("Pixel aspect ratio", selection: $pixelAspectRatio) {
                    ForEach(PixelAspectRatio.presets) { Text($0.name).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible).frame(width: Self.controlWidth)
                .help("The shape of one pixel. Square for everything but video for non-square-pixel formats.")
            }
            backgroundRow

            Spacer(minLength: Theme.space2)

            Button {
                templateName = suggestedTemplateName
                savingTemplate = true
            } label: {
                Label("Save as Template…", systemImage: "bookmark").frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromaButtonStyle(.secondary))
            .help("Keep these settings as a template in Saved")
            .popover(isPresented: $savingTemplate, arrowEdge: .top) {
                NamePrompt(title: "Save as Template", fieldLabel: "Template name", text: $templateName, actionTitle: "Save",
                           note: "Saves the size and its unit, resolution, color mode and depth, profile, pixel aspect ratio and background.",
                           onCancel: { savingTemplate = false }) {
                    saveTemplate()
                }
            }
        }
        .padding(Theme.space4)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.bg)
    }

    /// A settings row: a fixed label column, then the control filling the rest.
    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: Self.labelWidth, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: Theme.hitMin)
    }

    /// A row whose label scrubs its numeric value (drag left/right).
    private func row<Content: View>(_ label: String, scrub: Binding<Double>, range: ClosedRange<Double>, precision: Int,
                                    perPoint: Double, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            ScrubLabel(title: label, value: scrub, range: range, perPoint: perPoint, precision: precision)
                .frame(width: Self.labelWidth, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: Theme.hitMin)
    }

    private func sizeRow(_ label: String, _ pixels: Binding<Double>) -> some View {
        let u = unit, res = resolution, p = u.fieldPrecision
        let shown = Binding<Double>(
            get: { NumberText.quantize(u.fromPixels(pixels.wrappedValue, resolution: res, reference: 0), precision: p) },
            set: { pixels.wrappedValue = clamp(u.toPixels($0, resolution: res, reference: 0), 1, maxDocumentSide) })
        let lo = max(NumberText.quantize(u.fromPixels(1, resolution: res, reference: 0), precision: p), pow(10, -Double(p)))
        let range = lo...u.fromPixels(maxDocumentSide, resolution: res, reference: 0)
        return row(label, scrub: shown, range: range, precision: p, perPoint: u == .pixels ? 1 : u.fieldStep / 10) {
            NumericField(value: shown, range: range, precision: p, unit: u.suffix, step: u.fieldStep,
                         width: Self.controlWidth, alignment: .leading, accessibilityName: label)
        }
    }

    private var resolutionRow: some View {
        let ru = resolutionUnit
        let shown = Binding<Double>(
            get: { NumberText.quantize(ru.fromPPI(resolution), precision: 2) },
            set: { setResolution(ru.toPPI($0)) })
        let range = NumberText.quantize(ru.fromPPI(1), precision: 2)...ru.fromPPI(10_000)
        return row("Resolution", scrub: shown, range: range, precision: 2, perPoint: 1) {
            HStack(spacing: Theme.space1) {
                NumericField(value: shown, range: range, precision: 2, step: 1,
                             width: Self.controlWidth - Self.sideMenuWidth - Theme.space1, alignment: .leading,
                             accessibilityName: "Resolution in \(ru.label.lowercased())")
                Picker("Resolution unit", selection: Binding(get: { ru }, set: { storedResolutionUnit = $0.rawValue })) {
                    ForEach(ResolutionUnit.allCases) { Text($0.suffix).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible).frame(width: Self.sideMenuWidth)
                .help("Show resolution in pixels per inch or pixels per centimeter")
            }
        }
    }

    /// Resolution edits keep a physical size (8.5 × 11 in stays 8.5 × 11 in; the pixels change), and keep the
    /// pixels when the size is in pixels.
    private func setResolution(_ ppi: Double) {
        let new = clamp(ppi, 1, 10_000)
        guard new != resolution else { return }
        (width, height) = NewDocumentSummary.pixels(width, height, from: resolution, to: new, unit: unit)
        resolution = new
    }

    private var colorModeRow: some View {
        row("Color mode") {
            HStack(spacing: Theme.space1) {
                Picker("Color mode", selection: Binding(get: { colorMode }, set: { setColorMode($0) })) {
                    ForEach(ColorMode.allCases) { m in
                        Text(m.isEditingSupported ? Self.modeName(m) : "\(Self.modeName(m)) (coming soon)").tag(m)
                            .disabled(!m.isEditingSupported)
                    }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible)
                .frame(width: Self.controlWidth - Self.sideMenuWidth - Theme.space1)
                .help("Color mode: \(colorMode.displayName)")
                BitDepthMenu(mode: colorMode, depth: $bitDepth).frame(width: Self.sideMenuWidth)
            }
        }
    }

    /// Menu names short enough for the half-width menu ("RGB", not "RGB Color").
    private static func modeName(_ m: ColorMode) -> String { m == .grayscale ? "Grayscale" : m.shortName }

    private func setColorMode(_ mode: ColorMode) {
        guard mode.isEditingSupported else { return }
        colorMode = mode
        bitDepth = mode.clampedDepth(bitDepth)
        ensureValidProfile()
    }

    @ViewBuilder private var profileRow: some View {
        row("Profile") {
            if let model = ProfileGate.model(for: colorMode), Self.profileUnavailableReason(colorMode, depth: bitDepth) == nil {
                ProfilePicker(label: "Color profile", library: library, models: [model], action: profileAction,
                              subject: profileSubject, selection: $profileID, width: Self.controlWidth)
            } else {
                Picker("Color profile", selection: .constant(0)) { Text("None").tag(0) }
                    .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible).frame(width: Self.controlWidth)
                    .disabled(because: Self.profileUnavailableReason(colorMode, depth: bitDepth))
            }
        }
    }

    /// Why the profile control is off for a mode and depth (nil when the mode has profiles to choose).
    static func profileUnavailableReason(_ mode: ColorMode, depth: BitDepth = .eight) -> String? {
        switch mode {
        case .rgb, .cmyk: nil
        case .grayscale: depth == .thirtyTwo ? "32-bit Grayscale uses the RGB working space, so it has no gray profile." : nil
        case .bitmap: "Bitmap documents are pure black and white, so they don't use a color profile."
        case .lab: "Lab is device-independent, so it doesn't use a color profile."
        }
    }

    /// Keeps the chosen profile one the engine allows for the mode and depth: the current choice if it still
    /// fits, else its linear-light version at 32 bits, else the Color Settings default (or its linear version),
    /// else the first profile that fits.
    private func ensureValidProfile() {
        guard let id = NewDocumentProfileChoice.valid(profileID, library: library, settings: app.colorSettings,
                                                      mode: colorMode, depth: bitDepth) else { return }
        if id != profileID { profileID = id }
    }

    /// A saved template's own profile, listed before the catalog arrived, switches to the catalog entry with
    /// the same bytes once it can be found.
    private func rematchTemplateProfile() {
        guard let id = profileID, id.hasPrefix("file:"), let option = library.option(id),
              let digest = option.digest, let match = library.option(digest: digest), match.isCatalogEntry else { return }
        profileID = match.id
    }

    private var backgroundRow: some View {
        row("Background") {
            HStack(spacing: Theme.space1) {
                Picker("Background", selection: $background) {
                    ForEach(NewDocumentBackground.allCases) { Text($0 == .custom ? "Custom…" : $0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible)
                .frame(width: Self.controlWidth - Self.colorWellWidth - Theme.space1)
                // Always shown so the row keeps its footprint; changing the color picks Custom.
                ColorWell(label: "Custom background color",
                          color: Binding(get: { customBackground }, set: { customBackground = $0; background = .custom }))
                    // No document yet: the color belongs to the mode and profile chosen here.
                    .environment(\.documentColors, InterfaceColors.newDocument(mode: colorMode, depth: bitDepth,
                                                                                profile: workingProfile))
                    .frame(width: Self.colorWellWidth)
            }
        }
    }

    private func orientationButton(portrait: Bool) -> some View {
        let on = portrait ? height > width : width > height
        return Button {
            if on == false, width != height { swap(&width, &height) }
        } label: {
            Image(systemName: portrait ? "rectangle.portrait" : "rectangle")
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: on))
        .help(portrait ? "Portrait" : "Landscape")
        .accessibilityLabel(portrait ? "Portrait" : "Landscape")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Templates

    /// Whether the settings match `t` (built-ins: size and resolution; saved: every setting).
    private func matches(_ t: DocumentTemplate, saved: Bool) -> Bool {
        NewDocumentSummary.matches(current, t, everySetting: saved)
    }

    private var currentTemplateName: String? {
        items.first { matches($0, saved: category == .saved) }?.name
    }

    private func apply(_ t: DocumentTemplate, saved: Bool) {
        width = t.exactWidth; height = t.exactHeight; resolution = t.resolution
        storedUnit = t.unit.rawValue
        storedResolutionUnit = t.resolutionUnit.rawValue
        pixelAspectRatio = t.pixelAspectRatio
        if saved {
            let mode = t.colorMode.isEditingSupported ? t.colorMode : .rgb
            colorMode = mode; bitDepth = mode.clampedDepth(t.bitDepth)
            let bytes: Data? = mode == .cmyk ? t.inkICC : (mode == .rgb || mode == .grayscale ? t.workingProfile.bytes : nil)
            if let bytes {
                do { profileID = library.adopt(try ProfileOption.bytes(bytes)).id }
                catch { creationError = error.localizedDescription; return }
            } else if mode == .cmyk {
                profileID = app.colorSettings.profileID(for: .cmyk)
            }
            ensureValidProfile()
            background = t.background; customBackground = t.customBackground
        }
    }

    private var suggestedTemplateName: String {
        if let n = currentTemplateName, category != .saved { return n }
        return trimmedName.hasPrefix("Untitled") || trimmedName.isEmpty ? current.sizeSummary : trimmedName
    }

    private func saveTemplate() {
        var t = current
        t.name = templateName
        templates.add(t)
        savingTemplate = false
        storedCategory = TemplateCategory.saved.rawValue
    }

    private func create() {
        guard !trimmedName.isEmpty else { return }
        if let problem = profileProblem { creationError = problem; return }
        let t = current
        let spec = NewDocumentSpec(name: trimmedName, size: IntSize(width: t.width, height: t.height),
                                   resolution: resolution, workingProfile: workingProfile,
                                   background: background.contents(custom: customBackground),
                                   colorMode: colorMode, bitDepth: bitDepth, pixelAspectRatio: pixelAspectRatio)
        if colorMode == .cmyk {
            guard let ink = selectedProfile?.ink else { creationError = "Choose a CMYK profile."; return }
            do {
                try app.createInkDocument(spec, profile: ink)
                close()
            } catch { creationError = error.localizedDescription }
            return
        }
        let format = t.pixelFormat
        close()
        app.createDocument(spec, pixelFormat: format)
    }
}

/// Which profile New Document keeps selected when the mode or depth changes, kept out of the view for tests.
enum NewDocumentProfileChoice {
    /// The option ID to select so the choice is always one the gate allows, or nil when the mode has no profiles.
    @MainActor
    static func valid(_ current: String?, library: ProfileLibrary, settings: ColorSettings,
                      mode: ColorMode, depth: BitDepth) -> String? {
        guard let model = ProfileGate.model(for: mode),
              NewDocumentDialog.profileUnavailableReason(mode, depth: depth) == nil else { return nil }
        let action = ProfileAction.create(mode, depth), subject = ProfileSubject(mode: mode, depth: depth)
        func allowed(_ id: String?) -> Bool {
            guard let id, let option = library.optionNow(id), option.model == model else { return false }
            return ProfileGate.decide(option, action: action, subject: subject).isAllowed
        }
        func linear(_ id: String?) -> String? {
            guard let id, !id.hasSuffix(".linear") else { return nil }
            return (try? ProfileCatalog.entry(id: id)?.linearVariant())??.id
        }
        let preferred = settings.profileID(for: model)
        for candidate in [current, linear(current), preferred, linear(preferred)] where allowed(candidate) {
            return candidate
        }
        return library.options(for: model).first { ProfileGate.decide($0, action: action, subject: subject).isAllowed }?.id
    }
}

/// The New Document footer line and template matching, kept out of the view so they can be tested.
struct NewDocumentSummary {
    let text: String
    let spoken: String

    init(_ t: DocumentTemplate) {
        let bytes = Self.imageBytes(width: t.width, height: t.height, mode: t.colorMode, depth: t.bitDepth,
                                    alpha: t.background == .transparent)
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
        let mode = "\(t.colorMode.shortName) \(t.bitDepth.shortName)"
        let physical = t.unit == .pixels ? "" : " · \(t.sizeSummary)"
        text = "\(t.pixelSummary)\(physical) · \(mode) · \(size)"
        spoken = "Document size \(t.width) by \(t.height) pixels, \(t.colorMode.displayName), \(t.bitDepth.displayName), \(size)"
    }

    /// Image data size: one plane per color channel (plus alpha when the document
    /// starts transparent) at the mode's depth; bitmap packs 8 pixels per byte.
    static func imageBytes(width: Int, height: Int, mode: ColorMode, depth: BitDepth, alpha: Bool) -> Int64 {
        let w = Int64(max(width, 0)), h = Int64(max(height, 0))
        if mode == .bitmap { return (w + 7) / 8 * h }
        let channels: Int64 = switch mode {
        case .bitmap, .grayscale: 1
        case .rgb, .lab: 3
        case .cmyk: 4
        }
        return w * h * (channels + (alpha ? 1 : 0)) * Int64(depth.rawValue) / 8
    }

    /// The pixel size after a resolution change: a physical size is kept (more pixels at a higher resolution);
    /// a size in pixels keeps its pixels.
    static func pixels(_ w: Double, _ h: Double, from old: Double, to new: Double, unit: LengthUnit) -> (Double, Double) {
        guard unit.isPhysical, old > 0 else { return (w, h) }
        let scale = new / old
        return (clamp(w * scale, 1, maxDocumentSide), clamp(h * scale, 1, maxDocumentSide))
    }

    /// Whether the settings `a` match template `t` to the pixel (built-ins: size and resolution; saved: every setting).
    static func matches(_ a: DocumentTemplate, _ t: DocumentTemplate, everySetting: Bool) -> Bool {
        guard abs(a.exactWidth - t.exactWidth) < 0.5, abs(a.exactHeight - t.exactHeight) < 0.5,
              abs(a.resolution - t.resolution) < 0.005 else { return false }
        guard everySetting else { return true }
        return a.colorMode == t.colorMode && a.bitDepth == t.bitDepth && a.pixelAspectRatio == t.pixelAspectRatio
            && a.background == t.background && (a.background != .custom || a.customBackground == t.customBackground)
            && ((a.colorMode != .rgb && a.colorMode != .grayscale) || a.workingProfile.digest == t.workingProfile.digest)
            && (a.colorMode != .cmyk || a.inkICC == t.inkICC)
    }
}

// MARK: - Pieces

/// The channel depths a color mode offers. Its tooltip lists them, or says why there is nothing to choose.
struct BitDepthMenu: View {
    let mode: ColorMode
    @Binding var depth: BitDepth

    var body: some View {
        let depths = mode.supportedDepths
        let reason = depths.count == 1 ? "\(mode.displayName) is always \(depth.displayName.lowercased())." : nil
        Picker("Bit depth", selection: $depth) {
            ForEach(depths) { Text($0.shortName).tag($0) }
        }
        .labelsHidden().pickerStyle(.menu).buttonSizing(.flexible)
        // One help tag: an outer one replaces any inside it, even when it is empty.
        .disabled(reason != nil)
        .help(reason ?? "Bits per channel. \(mode.displayName) offers \(depths.map(\.shortName).joined(separator: ", ")).")
    }
}

private struct CategoryRow: View {
    let category: TemplateCategory
    let count: Int?
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.space2) {
                Image(systemName: category.symbol)
                    .frame(width: 18)
                    .foregroundStyle(isSelected ? Theme.accent : Theme.muted)
                Text(category.title).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1)
                Spacer(minLength: 0)
                if let count, count > 0 {
                    Text("\(count)").font(Theme.textLabel).foregroundStyle(Theme.muted).monospacedDigit()
                }
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.rowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.radius)
                .fill(isSelected ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TemplateTile: View {
    let template: DocumentTemplate
    let isSaved: Bool
    let isSelected: Bool
    let select: () -> Void
    let create: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: select) {
                VStack(alignment: .leading, spacing: Theme.space2) {
                    ZStack {
                        RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                        PageGlyph(width: template.width, height: template.height,
                                  fill: isSaved ? template.background : nil, customColor: template.customBackground,
                                  colors: InterfaceColors.newDocument(mode: template.colorMode, depth: template.bitDepth,
                                                                      profile: template.workingProfile))
                    }
                    .frame(height: 76)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(template.name).font(Theme.textBody).foregroundStyle(Theme.fg)
                            .lineLimit(1).truncationMode(.tail)
                        Text(template.sizeSummary).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .monospacedDigit().lineLimit(1)
                        Text(secondaryDetail).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .monospacedDigit().lineLimit(1)
                    }
                }
                .padding(Theme.space2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isSelected ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius)
                    .strokeBorder(isSelected ? Theme.accent : .clear, lineWidth: 1.5))
                .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            }
            .buttonStyle(TileButtonStyle())
            .simultaneousGesture(TapGesture(count: 2).onEnded { create() })
            .help("\(template.detail) — double-click to create")
            .accessibilityLabel("\(template.name), \(template.detail)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Create document") { create() }

            if isSaved {
                Menu {
                    Button("Create Document", action: create)
                    Button("Rename…", action: rename)
                    Divider()
                    Button("Delete Template", role: .destructive, action: delete)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .buttonStyle(ChromaIconButtonStyle(size: 22))
                .menuIndicator(.hidden)
                .fixedSize()
                .background(Circle().fill(Theme.surface).opacity(0.9))
                .padding(Theme.space2 + 2)
                .opacity(hovering || isSelected ? 1 : 0)
                .allowsHitTesting(hovering || isSelected)
                .help("Template actions")
                .accessibilityLabel("Actions for \(template.name)")
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Create Document", action: create)
            if isSaved {
                Button("Rename…", action: rename)
                Divider()
                Button("Delete Template", role: .destructive, action: delete)
            }
        }
    }

    /// Resolution, plus the mode and depth for saved templates (built-ins are RGB 8-bit).
    private var secondaryDetail: String {
        guard isSaved else { return template.resolutionSummary }
        return "\(template.resolutionSummary) · \(template.colorMode.shortName) \(template.bitDepth.shortName)"
    }
}

/// The page's proportions, filled with its background when known (saved templates).
private struct PageGlyph: View {
    let width: Int
    let height: Int
    let fill: NewDocumentBackground?
    let customColor: RGBA
    /// The template's mode and profile, which give `customColor` its meaning.
    let colors: InterfaceColors

    var body: some View {
        let box = CGSize(width: 72, height: 56)
        let aspect = Double(max(width, 1)) / Double(max(height, 1))
        let w = aspect >= box.width / box.height ? box.width : box.height * aspect
        let h = w / aspect
        ZStack {
            switch fill {
            case .white: Rectangle().fill(Color.white)
            case .black: Rectangle().fill(Color.black)
            case .custom: Rectangle().fill(colors.opaquePreview(customColor))
            case .transparent: Checkerboard(cell: 5)
            case nil: Rectangle().fill(Theme.surface)
            }
        }
        .frame(width: max(w, 4), height: max(h, 4))
        .clipShape(RoundedRectangle(cornerRadius: 2))
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.lineStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}

/// A small name prompt shown in a popover (Save as Template, Rename Template, projects). Return saves, Escape cancels.
struct NamePrompt: View {
    let title: String
    let fieldLabel: String
    @Binding var text: String
    let actionTitle: String
    let note: String?
    let onCancel: () -> Void
    let onSave: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let empty = text.trimmingCharacters(in: .whitespaces).isEmpty
        VStack(alignment: .leading, spacing: Theme.space3) {
            Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
            TextField(fieldLabel, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if !empty { onSave() } }
            if let note {
                Text(note).font(Theme.textLabel).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.space2) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onSave)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(because: empty ? "Enter a name first." : nil)
            }
        }
        .padding(Theme.space4)
        .frame(width: 260)
        .onAppear { focused = true }
    }
}
