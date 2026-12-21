// File ▸ New: a live canvas over the template gallery, beside the new document's settings. Picking a template fills
// the settings and reshapes the canvas; dragging the canvas or editing a value leaves the template, and a card stays
// highlighted only while the settings still match it. Double-click a card to create right away.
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
    var startingCategory: TemplateCategory?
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

    @State private var query = ""
    /// The card picked last, so only one is highlighted when two templates have the same settings.
    @State private var pickedID: UUID?
    @FocusState private var nameFocused: Bool

    /// The sheet's size where there is room for it.
    static let size = CGSize(width: 1080, height: 680)
    /// The smallest sheet, also the Start window's minimum content size.
    static let minSize = CGSize(width: 900, height: 600)
    /// Set once, when the sheet opens.
    @State private var sheetSize: CGSize
    private static let detailsWidth: CGFloat = 340
    private static let detailsPadding: CGFloat = 20
    /// Three columns line the settings up: two for numbers and a wider one for menus.
    private static let menuColumn: CGFloat = 108
    private static let numberColumn: CGFloat = (detailsWidth - detailsPadding * 2 - menuColumn - Theme.space2 * 2) / 2

    /// `available` is the window the sheet opens on; by default the one in front.
    init(startingTemplate: DocumentTemplate? = nil, startingTemplateIsSaved: Bool = false,
         startingCategory: TemplateCategory? = nil, available: CGSize? = nil) {
        self.startingTemplate = startingTemplate
        self.startingTemplateIsSaved = startingTemplateIsSaved
        self.startingCategory = startingCategory
        _sheetSize = State(initialValue: Self.size(in: available ?? NSApp?.mainWindow?.contentView?.bounds.size))
    }

    static func size(in available: CGSize?) -> CGSize {
        guard let available else { return size }
        return CGSize(width: clamp(available.width, minSize.width, size.width),
                      height: clamp(available.height, minSize.height, size.height))
    }

    private var category: TemplateCategory {
        TemplateCategory(rawValue: storedCategory) ?? (templates.saved.isEmpty ? .web : .saved)
    }
    private var unit: LengthUnit {
        let u = LengthUnit(rawValue: storedUnit) ?? .pixels
        return u == .percent ? .pixels : u
    }
    private var resolutionUnit: ResolutionUnit { ResolutionUnit(rawValue: storedResolutionUnit) ?? .pixelsPerInch }
    /// The gallery: the chosen category, or every template that matches the search.
    private var items: [StartTemplate] {
        func all(_ c: TemplateCategory) -> [StartTemplate] {
            (c == .saved ? templates.saved : c.builtIns).map { StartTemplate(category: c, template: $0) }
        }
        return isSearching ? TemplateCategory.allCases.flatMap(all).filter { $0.matches(query) } : all(category)
    }
    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var selected: StartTemplate? {
        let matching = items.filter { matches($0.template, saved: $0.isSaved) }
        return matching.first { $0.id == pickedID } ?? matching.first
    }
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
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                NewDocumentStage(document: current, colors: newColors) { size in
                    width = size.width; height = size.height
                }
                .frame(height: (sheetSize.height * 0.5).rounded())
                gallery
            }
            Rectangle().fill(Theme.line).frame(width: 1)
            details.frame(width: Self.detailsWidth)
        }
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(Theme.surface)
        .ignoresSafeArea()
        .defaultFocus($nameFocused, true)
        .alert("Unable to create document", isPresented: Binding(get: { creationError != nil }, set: { if !$0 { creationError = nil } })) {
            Button("OK") { creationError = nil }
        } message: { Text(creationError ?? "") }
        .onAppear {
            library.load()
            if profileID == nil { profileID = app.colorSettings.profileID(for: .rgb) }
            if !appliedStartingTemplate, let t = startingTemplate {
                appliedStartingTemplate = true
                if let startingCategory { storedCategory = startingCategory.rawValue }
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

    /// How the new document will show its colors. No document yet: they belong to the mode and profile chosen here.
    private var newColors: InterfaceColors { .newDocument(mode: colorMode, depth: bitDepth, profile: workingProfile) }

    // MARK: Gallery

    private var gallery: some View {
        let items = items, selected = selected
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    categories
                    Spacer(minLength: Theme.space2)
                    StartSearch(title: "Search templates", query: $query, width: 164)
                }
                VStack(alignment: .leading, spacing: Theme.space2) {
                    StartSearch(title: "Search templates", query: $query)
                    categories
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.space5).padding(.vertical, Theme.space3)
            if items.isEmpty {
                Group {
                    if isSearching { StartNoResults(query: $query) } else { savedEmptyState }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: Theme.space3)], spacing: Theme.space3) {
                        ForEach(items) { card($0, isSelected: $0.id == selected?.id) }
                    }
                    .padding(.horizontal, Theme.space5)
                    .padding(.top, Theme.space1).padding(.bottom, Theme.space5)
                }
                // Another category starts at its top.
                .id(isSearching ? nil : category)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.bg)
    }

    private var categories: some View {
        HStack(spacing: 2) {
            ForEach(TemplateCategory.allCases) { c in
                CategoryTab(title: c.title, isSelected: !isSearching && c == category) {
                    storedCategory = c.rawValue
                    query = ""
                }
            }
        }
        .fixedSize()
        .padding(.leading, -Theme.space2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Template categories")
    }

    private func card(_ item: StartTemplate, isSelected: Bool) -> some View {
        let t = item.template
        return TemplateTile(
            item: item, isSelected: isSelected,
            select: { pick(item) },
            create: { pick(item); create() },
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

    private func pick(_ item: StartTemplate) {
        pickedID = item.id
        apply(item.template, saved: item.isSaved)
    }

    private var savedEmptyState: some View {
        VStack(spacing: Theme.space2) {
            Text("No saved templates yet").font(Theme.textTitle).foregroundStyle(Theme.fg)
            Text("Set up a document, then choose Save as Template to keep it here.")
                .font(Theme.textBody).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
        }
        .padding(Theme.space4)
    }

    // MARK: Settings

    private var details: some View {
        VStack(alignment: .leading, spacing: sheetSize.height < Self.size.height ? Theme.space3 : Theme.space4) {
            setting("Name") {
                TextField("Name", text: $name).textFieldStyle(.plain).font(Theme.textBody)
                    .focused($nameFocused)
                    .padding(.horizontal, Theme.space2)
                    .frame(height: Theme.hitMin)
                    .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius)
                        .strokeBorder(nameFocused ? Theme.accent : Theme.line, lineWidth: nameFocused ? 1.5 : 1))
            }
            HStack(spacing: Theme.space2) {
                sizeField("Width", $width)
                sizeField("Height", $height)
                setting("Units") {
                    FieldMenu(label: "Units", selection: Binding(get: { unit }, set: { storedUnit = $0.rawValue }),
                              options: LengthUnit.documentUnits, title: \.label)
                }
            }
            HStack(spacing: Theme.space2) {
                resolutionSettings
                setting("Orientation") { OrientationControl(width: $width, height: $height) }
            }
            Rectangle().fill(Theme.line).frame(height: 1).padding(.vertical, Theme.space1)
            HStack(spacing: Theme.space2) {
                setting("Color mode") {
                    FieldMenu(label: "Color mode", selection: Binding(get: { colorMode }, set: { setColorMode($0) }),
                              options: ColorMode.allCases, title: \.displayName)
                }
                setting("Bit depth") { BitDepthMenu(mode: colorMode, depth: $bitDepth) }.frame(width: Self.menuColumn)
            }
            setting("Color profile") { profileControl }
            setting("Background", value: background.label) {
                BackgroundSwatches(background: $background, custom: $customBackground, colors: newColors)
            }
            setting("Pixel aspect ratio") {
                FieldMenu(label: "Pixel aspect ratio", selection: $pixelAspectRatio, options: PixelAspectRatio.presets, title: \.name)
                    .help("The shape of one pixel. Square for everything but video for non-square-pixel formats.")
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(Self.detailsPadding)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.surface)
    }

    private var actions: some View {
        VStack(spacing: Theme.space2) {
            Button {
                templateName = suggestedTemplateName
                savingTemplate = true
            } label: {
                Label("Save as Template…", systemImage: "bookmark").frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromaButtonStyle(.ghost))
            .help("Keep these settings as a template in Saved")
            .popover(isPresented: $savingTemplate, arrowEdge: .top) {
                NamePrompt(title: "Save as Template", fieldLabel: "Template name", text: $templateName, actionTitle: "Save",
                           note: "Saves the size and its unit, resolution, color mode and depth, profile, pixel aspect ratio and background.",
                           onCancel: { savingTemplate = false }) {
                    saveTemplate()
                }
            }
            HStack(spacing: Theme.space2) {
                Button { close() } label: { Text("Cancel").frame(width: 72, height: Theme.toolButton) }
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(action: create) {
                    Text("Create").font(Theme.textHeading).frame(maxWidth: .infinity).frame(height: Theme.toolButton)
                }
                .buttonStyle(ChromaButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(because: trimmedName.isEmpty ? "Name the document first." : profileProblem)
            }
        }
    }

    /// A control under its name, with the choice beside the name where the control shows only a picture of it.
    private func setting<Content: View>(_ label: String, value: String? = nil, shows: Bool = true, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            HStack(spacing: Theme.space1 + 2) {
                Text(label).foregroundStyle(Theme.muted)
                if let value { Text(value).foregroundStyle(Theme.fg) }
            }
            .font(Theme.textLabel).lineLimit(1)
            .opacity(shows ? 1 : 0)
            .accessibilityHidden(true)
            content()
        }
    }

    /// A number whose name scrubs it (drag left/right).
    private func number(_ label: String, _ value: Binding<Double>, range: ClosedRange<Double>, precision: Int, unit: String = "",
                        step: Double, perPoint: Double, spoken: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: Theme.space1) {
            ScrubLabel(title: label, value: value, range: range, perPoint: perPoint, precision: precision)
            NumericField(value: value, range: range, precision: precision, unit: unit, step: step, width: Self.numberColumn,
                         alignment: .leading, height: Theme.hitMin, followsOtherChanges: true, accessibilityName: spoken ?? label)
        }
    }

    private func sizeField(_ label: String, _ pixels: Binding<Double>) -> some View {
        let u = unit, res = resolution, p = u.fieldPrecision
        let shown = Binding<Double>(
            get: { NumberText.quantize(u.fromPixels(pixels.wrappedValue, resolution: res, reference: 0), precision: p) },
            set: { pixels.wrappedValue = clamp(u.toPixels($0, resolution: res, reference: 0), 1, maxDocumentSide) })
        let lo = max(NumberText.quantize(u.fromPixels(1, resolution: res, reference: 0), precision: p), pow(10, -Double(p)))
        let range = lo...u.fromPixels(maxDocumentSide, resolution: res, reference: 0)
        return number(label, shown, range: range, precision: p, unit: u.suffix, step: u.fieldStep,
                      perPoint: u == .pixels ? 1 : u.fieldStep / 10)
    }

    @ViewBuilder private var resolutionSettings: some View {
        let ru = resolutionUnit
        let shown = Binding<Double>(
            get: { NumberText.quantize(ru.fromPPI(resolution), precision: 2) },
            set: { setResolution(ru.toPPI($0)) })
        let range = NumberText.quantize(ru.fromPPI(1), precision: 2)...ru.fromPPI(10_000)
        number("Resolution", shown, range: range, precision: 2, step: 1, perPoint: 1, spoken: "Resolution in \(ru.label.lowercased())")
        setting("Resolution unit", shows: false) {
            FieldMenu(label: "Resolution unit", selection: Binding(get: { ru }, set: { storedResolutionUnit = $0.rawValue }),
                      options: ResolutionUnit.allCases, title: \.label, shortTitle: \.suffix)
                .help("Show resolution in pixels per inch or pixels per centimeter")
        }
        .frame(width: Self.numberColumn)
    }

    /// Resolution edits keep a physical size (8.5 × 11 in stays 8.5 × 11 in; the pixels change), and keep the
    /// pixels when the size is in pixels.
    private func setResolution(_ ppi: Double) {
        let new = clamp(ppi, 1, 10_000)
        guard new != resolution else { return }
        (width, height) = NewDocumentSummary.pixels(width, height, from: resolution, to: new, unit: unit)
        resolution = new
    }

    private func setColorMode(_ mode: ColorMode) {
        colorMode = mode
        bitDepth = mode.clampedDepth(bitDepth)
        ensureValidProfile()
    }

    @ViewBuilder private var profileControl: some View {
        if let model = ProfileGate.model(for: colorMode), Self.profileUnavailableReason(colorMode, depth: bitDepth) == nil {
            ProfilePicker(label: "Color profile", library: library, models: [model], action: profileAction,
                          subject: profileSubject, selection: $profileID, looksLikeField: true)
        } else {
            FieldMenu(label: "Color profile", selection: .constant(0), options: [0], title: { _ in "None" })
                .disabled(because: Self.profileUnavailableReason(colorMode, depth: bitDepth))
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

    // MARK: Templates

    /// Whether the settings match `t` (built-ins: size and resolution; saved: every setting).
    private func matches(_ t: DocumentTemplate, saved: Bool) -> Bool {
        NewDocumentSummary.matches(current, t, everySetting: saved)
    }

    private func apply(_ t: DocumentTemplate, saved: Bool) {
        width = t.exactWidth; height = t.exactHeight; resolution = t.resolution
        storedUnit = t.unit.rawValue
        storedResolutionUnit = t.resolutionUnit.rawValue
        pixelAspectRatio = t.pixelAspectRatio
        if saved {
            let mode = t.colorMode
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
        if let selected, !selected.isSaved { return selected.template.name }
        return trimmedName.hasPrefix("Untitled") || trimmedName.isEmpty ? current.sizeSummary : trimmedName
    }

    private func saveTemplate() {
        var t = current
        t.name = templateName
        pickedID = templates.add(t).id
        savingTemplate = false
        query = ""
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

/// A category over the gallery. The tint marks the chosen one, so a tab keeps its width.
private struct CategoryTab: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.textBody).foregroundStyle(isSelected ? Theme.fg : Theme.muted)
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.hitMin)
                .background(RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(isSelected ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TemplateTile: View {
    let item: StartTemplate
    let isSelected: Bool
    let select: () -> Void
    let create: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        let template = item.template
        ZStack(alignment: .topTrailing) {
            Button(action: select) {
                TemplateCard(item: item, detail: detail, isHovered: hovering, isSelected: isSelected)
            }
            .buttonStyle(TileButtonStyle())
            .simultaneousGesture(TapGesture(count: 2).onEnded { create() })
            .help("\(template.detail). Double-click to create.")
            .accessibilityLabel("\(template.name), \(template.detail)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Create document") { create() }

            if item.isSaved {
                Menu {
                    Button("Create Document", action: create)
                    Button("Rename…", action: rename)
                    Divider()
                    Button("Delete Template", role: .destructive, action: delete)
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Actions for \(template.name)")
                }
                .menuStyle(.button)
                .buttonStyle(ChromaIconButtonStyle(size: 22))
                .menuIndicator(.hidden)
                .fixedSize()
                .background(Circle().fill(Theme.surface).opacity(0.9))
                .padding(Theme.space2)
                .opacity(hovering || isSelected ? 1 : 0)
                .allowsHitTesting(hovering || isSelected)
                .help("Template actions")
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Create Document", action: create)
            if item.isSaved {
                Button("Rename…", action: rename)
                Divider()
                Button("Delete Template", role: .destructive, action: delete)
            }
        }
    }

    /// Resolution, plus the mode and depth for saved templates (built-ins leave those as they are).
    private var detail: String {
        let t = item.template
        return item.isSaved ? "\(t.resolutionSummary) · \(t.colorMode.shortName) \(t.bitDepth.shortName)" : t.resolutionSummary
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
