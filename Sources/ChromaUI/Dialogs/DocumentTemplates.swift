// File ▸ New's template gallery: the built-in catalog by category and the person's saved templates (kept in
// UserDefaults as JSON, app-wide). Every template carries the unit it's usually quoted in (US Letter in inches,
// a story in pixels, A4 in millimeters) so the dialog shows it that way.
import ChromaCore
import Foundation
import Observation

/// What a new document's first layer is filled with. `custom` uses the template's or dialog's custom color.
enum NewDocumentBackground: String, CaseIterable, Identifiable, Sendable {
    case white, black, transparent, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .white: "White"
        case .black: "Black"
        case .transparent: "Transparent"
        case .custom: "Custom"
        }
    }
    func contents(custom color: RGBA) -> BackgroundContents {
        switch self {
        case .white: .white
        case .black: .black
        case .transparent: .transparent
        case .custom: .custom(color.withAlpha(1))
        }
    }
}

extension NewDocumentBackground: Codable {
    /// Templates saved before Custom existed stored `backgroundColor` (the app's background swatch); they come
    /// back as Custom (the color is restored by `DocumentTemplate`'s decoder).
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = raw == "backgroundColor" ? .custom : (NewDocumentBackground(rawValue: raw) ?? .white)
    }
}

/// A document setup: a built-in preset or one the person saved.
///
/// The size is kept as fractional pixels at `resolution` (`exactWidth`/`exactHeight`) so a physical size such
/// as 210 mm reads back as exactly 210 mm; `width`/`height` are the whole pixels the document gets.
struct DocumentTemplate: Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var exactWidth: Double
    var exactHeight: Double
    var resolution: Double
    /// The unit the size is shown in when the template is picked.
    var unit: LengthUnit = .pixels
    var resolutionUnit: ResolutionUnit = .pixelsPerInch
    var colorMode: ColorMode = .rgb
    var bitDepth: BitDepth = .eight
    var workingProfile: WorkingColorProfile = .sRGB
    var colorProfile: ColorProfile { workingProfile.legacyName ?? .sRGB }
    var inkICC: Data?
    var pixelAspectRatio: PixelAspectRatio = .square
    var background: NewDocumentBackground = .white
    /// The fill when `background == .custom`.
    var customBackground: RGBA = .white
    var created = Date()

    /// A pixel-sized template.
    init(id: UUID = UUID(), name: String, width: Int, height: Int, resolution: Double, unit: LengthUnit = .pixels,
         resolutionUnit: ResolutionUnit = .pixelsPerInch, colorMode: ColorMode = .rgb, bitDepth: BitDepth = .eight,
         colorProfile: ColorProfile = .sRGB, pixelAspectRatio: PixelAspectRatio = .square,
         background: NewDocumentBackground = .white, customBackground: RGBA = .white, created: Date = Date()) {
        self.init(id: id, name: name, exactWidth: Double(width), exactHeight: Double(height), resolution: resolution,
                  unit: unit, resolutionUnit: resolutionUnit, colorMode: colorMode, bitDepth: bitDepth,
                  colorProfile: colorProfile, pixelAspectRatio: pixelAspectRatio, background: background,
                  customBackground: customBackground, created: created)
    }

    init(id: UUID = UUID(), name: String, exactWidth: Double, exactHeight: Double, resolution: Double,
         unit: LengthUnit = .pixels, resolutionUnit: ResolutionUnit = .pixelsPerInch, colorMode: ColorMode = .rgb,
         bitDepth: BitDepth = .eight, colorProfile: ColorProfile = .sRGB, pixelAspectRatio: PixelAspectRatio = .square,
         background: NewDocumentBackground = .white, customBackground: RGBA = .white, created: Date = Date()) {
        self.id = id; self.name = name; self.exactWidth = exactWidth; self.exactHeight = exactHeight
        self.resolution = resolution; self.unit = unit == .percent ? .pixels : unit; self.resolutionUnit = resolutionUnit
        self.colorMode = colorMode; self.bitDepth = colorMode.clampedDepth(bitDepth); self.workingProfile = .system(colorProfile)
        self.pixelAspectRatio = pixelAspectRatio; self.background = background; self.customBackground = customBackground
        self.created = created
    }

    /// A template quoted in a physical unit: `physical(_:8.5, 11, .inches, ppi: 300)` → 2550 × 3300 px.
    static func physical(_ name: String, _ w: Double, _ h: Double, _ unit: LengthUnit, ppi: Double,
                         created: Date = .distantPast) -> DocumentTemplate {
        DocumentTemplate(name: name, exactWidth: unit.toPixels(w, resolution: ppi, reference: 0),
                         exactHeight: unit.toPixels(h, resolution: ppi, reference: 0), resolution: ppi, unit: unit,
                         created: created)
    }

    /// Whole document pixels.
    var width: Int { max(1, Int(exactWidth.rounded())) }
    var height: Int { max(1, Int(exactHeight.rounded())) }
    var isPortrait: Bool { height > width }
    /// The storage format the engine needs for this depth (1- and 8-bit documents store 8-bit pixels).
    var pixelFormat: PixelFormat { colorMode.pixelFormat(for: bitDepth) }

    var pixelSummary: String { "\(width) × \(height) px" }
    /// The size in the template's own unit: "8.5 × 11 in", "210 × 297 mm", "1080 × 1920 px".
    var sizeSummary: String {
        guard unit != .pixels else { return pixelSummary }
        let p = unit.fieldPrecision
        let w = NumberText.format(unit.fromPixels(exactWidth, resolution: resolution, reference: 0), precision: p)
        let h = NumberText.format(unit.fromPixels(exactHeight, resolution: resolution, reference: 0), precision: p)
        return "\(w) × \(h) \(unit.suffix)"
    }
    var resolutionSummary: String {
        let v = resolutionUnit.fromPPI(resolution)
        return "\(NumberText.format(v, precision: v.rounded() == v ? 0 : 2)) \(resolutionUnit.suffix)"
    }
    var detail: String {
        unit == .pixels ? "\(pixelSummary) · \(resolutionSummary)" : "\(sizeSummary) · \(pixelSummary) · \(resolutionSummary)"
    }
}

extension DocumentTemplate: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, width, height, exactWidth, exactHeight, resolution, unit, resolutionUnit, colorMode, bitDepth
        case inkICC, workingICC, grayICCVersion, colorProfile, pixelFormat, pixelAspectRatio, background, customBackground, created
    }

    /// Reads every saved-template version: before units and color modes, templates stored whole pixels,
    /// a `pixelFormat` instead of a depth, and `backgroundColor` as a background.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Template"
        let w = try c.decodeIfPresent(Double.self, forKey: .width) ?? 1920
        let h = try c.decodeIfPresent(Double.self, forKey: .height) ?? 1080
        exactWidth = max(1, try c.decodeIfPresent(Double.self, forKey: .exactWidth) ?? w)
        exactHeight = max(1, try c.decodeIfPresent(Double.self, forKey: .exactHeight) ?? h)
        let res = try c.decodeIfPresent(Double.self, forKey: .resolution) ?? 72
        resolution = res > 0 ? res : 72
        let u = (try? c.decodeIfPresent(LengthUnit.self, forKey: .unit)) ?? .pixels
        unit = u == .percent ? .pixels : u
        resolutionUnit = (try? c.decodeIfPresent(ResolutionUnit.self, forKey: .resolutionUnit)) ?? .pixelsPerInch
        let mode = (try? c.decodeIfPresent(ColorMode.self, forKey: .colorMode)) ?? .rgb
        colorMode = mode
        if let depth = try? c.decodeIfPresent(BitDepth.self, forKey: .bitDepth) {
            bitDepth = mode.clampedDepth(depth)
        } else {
            let format = (try? c.decodeIfPresent(PixelFormat.self, forKey: .pixelFormat)) ?? .rgba8
            bitDepth = mode.clampedDepth(format.bitDepth)
        }
        inkICC = try c.decodeIfPresent(Data.self, forKey: .inkICC)
        let exact = try c.decodeIfPresent(WorkingColorProfile.self, forKey: .workingICC)
        if let version = try c.decodeIfPresent(Int.self, forKey: .grayICCVersion) {
            guard version == 1, colorMode == .grayscale, let exact else {
                throw DecodingError.dataCorruptedError(forKey: .grayICCVersion, in: c,
                                                       debugDescription: "Invalid grayscale template profile version.")
            }
            try exact.requireGray(.openPreserving, depth: bitDepth)
            workingProfile = exact
        } else if let exact {
            try exact.requireRGB(.openPreserving, depth: bitDepth)
            workingProfile = exact
        } else {
            let legacy = WorkingColorProfile.system((try? c.decodeIfPresent(ColorProfile.self, forKey: .colorProfile)) ?? .sRGB)
            workingProfile = colorMode == .grayscale && bitDepth != .thirtyTwo ? try .legacyGray(from: legacy) : legacy
        }
        pixelAspectRatio = (try? c.decodeIfPresent(PixelAspectRatio.self, forKey: .pixelAspectRatio)) ?? .square
        background = (try? c.decodeIfPresent(NewDocumentBackground.self, forKey: .background)) ?? .white
        // Old `backgroundColor` templates had no stored color; white is the app's default background swatch.
        customBackground = (try? c.decodeIfPresent(RGBA.self, forKey: .customBackground)) ?? .white
        created = (try? c.decodeIfPresent(Date.self, forKey: .created)) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        // Whole pixels and a pixel format too, so an older Chroma can still read the template.
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        let legacyFormat = pixelFormat == .rgba16u ? .rgba16f : pixelFormat
        try c.encode(legacyFormat, forKey: .pixelFormat)
        try c.encode(exactWidth, forKey: .exactWidth)
        try c.encode(exactHeight, forKey: .exactHeight)
        try c.encode(resolution, forKey: .resolution)
        try c.encode(unit, forKey: .unit)
        try c.encode(resolutionUnit, forKey: .resolutionUnit)
        try c.encode(colorMode, forKey: .colorMode)
        try c.encode(bitDepth, forKey: .bitDepth)
        try c.encodeIfPresent(workingProfile.legacyName, forKey: .colorProfile)
        if colorMode == .rgb { try c.encode(workingProfile.rgbRepresentation, forKey: .workingICC) }
        if colorMode == .grayscale, bitDepth != .thirtyTwo {
            try c.encode(1, forKey: .grayICCVersion)
            let gray = workingProfile.graySpace == nil ? WorkingColorProfile.genericGray() : workingProfile
            try c.encode(gray, forKey: .workingICC)
        }
        try c.encodeIfPresent(inkICC, forKey: .inkICC)
        try c.encode(pixelAspectRatio, forKey: .pixelAspectRatio)
        // Custom is written as the older `backgroundColor`, which every build reads (this decoder maps it back
        // to Custom and restores the color from `customBackground`); an older build would drop the whole list
        // over an unknown case.
        try c.encode(background == .custom ? "backgroundColor" : background.rawValue, forKey: .background)
        try c.encode(customBackground, forKey: .customBackground)
        try c.encode(created, forKey: .created)
    }
}

/// The New Document sidebar.
enum TemplateCategory: String, CaseIterable, Identifiable {
    case saved, photo, print, web, social, mobile, video, art
    var id: String { rawValue }
    var title: String {
        switch self {
        case .saved: "Saved"
        case .photo: "Photo"
        case .print: "Print"
        case .web: "Web"
        case .social: "Social"
        case .mobile: "Mobile"
        case .video: "Film & Video"
        case .art: "Art & Illustration"
        }
    }
    var symbol: String {
        switch self {
        case .saved: "bookmark"
        case .photo: "camera"
        case .print: "doc"
        case .web: "globe"
        case .social: "bubble.left.and.text.bubble.right"
        case .mobile: "iphone"
        case .video: "film"
        case .art: "paintbrush.pointed"
        }
    }

    /// The built-in presets of a category (empty for Saved).
    var builtIns: [DocumentTemplate] { BuiltInTemplates.all[self] ?? [] }
}

/// The built-in catalog, in the units the US print and design trades quote each size in: prints, paper and
/// art boards in inches at 300 ppi (US sizes first; ISO A sizes in millimeters), screens and video in pixels.
enum BuiltInTemplates {
    private static func px(_ name: String, _ w: Int, _ h: Int, _ ppi: Double = 72) -> DocumentTemplate {
        DocumentTemplate(name: name, width: w, height: h, resolution: ppi, created: .distantPast)
    }
    private static func inches(_ name: String, _ w: Double, _ h: Double, _ ppi: Double = 300) -> DocumentTemplate {
        .physical(name, w, h, .inches, ppi: ppi)
    }
    private static func mm(_ name: String, _ w: Double, _ h: Double, _ ppi: Double = 300) -> DocumentTemplate {
        .physical(name, w, h, .millimeters, ppi: ppi)
    }

    static let all: [TemplateCategory: [DocumentTemplate]] = [
        .photo: [
            inches("Landscape 4 × 6", 6, 4), inches("Portrait 4 × 6", 4, 6),
            inches("Landscape 5 × 7", 7, 5), inches("Portrait 5 × 7", 5, 7),
            inches("Portrait 8 × 10", 8, 10), inches("Portrait 11 × 14", 11, 14),
            inches("Square 12 × 12", 12, 12),
            px("24 MP (3:2)", 6000, 4000, 300), px("12 MP (4:3)", 4032, 3024, 72),
        ],
        .print: [
            inches("Letter", 8.5, 11), inches("Legal", 8.5, 14), inches("Tabloid", 11, 17),
            inches("Half Letter", 5.5, 8.5), inches("Postcard", 6, 4), inches("Business Card", 3.5, 2),
            inches("Poster 18 × 24", 18, 24), inches("Poster 24 × 36", 24, 36),
            mm("A5", 148, 210), mm("A4", 210, 297), mm("A3", 297, 420),
        ],
        .web: [
            px("Full HD", 1920, 1080), px("Desktop", 1440, 900), px("Laptop", 1366, 768),
            px("Large Desktop", 2560, 1440), px("Web Banner", 1200, 628), px("Leaderboard Ad", 728, 90),
            px("Medium Rectangle Ad", 300, 250),
        ],
        .social: [
            px("Square Post", 1080, 1080), px("Portrait Post", 1080, 1350), px("Story / Reel", 1080, 1920),
            px("Link Preview", 1200, 630), px("Video Thumbnail", 1280, 720), px("Profile Header", 1500, 500),
        ],
        .mobile: [
            px("iPhone 17 Pro", 1206, 2622, 460), px("iPhone 17 Pro Max", 1320, 2868, 460),
            px("iPad Pro 13\"", 2064, 2752, 264), px("iPad Air 11\"", 1640, 2360, 264),
            px("MacBook Pro 14\"", 3024, 1964, 254), px("Android (FHD+)", 1080, 2400, 420),
        ],
        .video: [
            px("HD 720p", 1280, 720), px("Full HD 1080p", 1920, 1080), px("4K UHD", 3840, 2160),
            px("DCI 4K", 4096, 2160), px("8K UHD", 7680, 4320), px("Vertical 1080p", 1080, 1920),
        ],
        .art: [
            inches("Sketch 9 × 12", 9, 12), inches("Drawing 11 × 14", 11, 14), inches("Drawing 18 × 24", 18, 24),
            inches("Square 10 × 10", 10, 10), inches("Comic Page (Bleed)", 6.875, 10.4375),
            px("Wallpaper 5K", 5120, 2880, 218), px("Texture 2K", 2048, 2048),
        ],
    ]
}

/// The person's saved New Document templates, newest first. App-wide; survives relaunch.
@Observable
@MainActor
final class DocumentTemplates {
    static let shared = DocumentTemplates()
    private(set) var saved: [DocumentTemplate]
    @ObservationIgnored private let defaults: UserDefaults
    static let key = "chroma.documentTemplates"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        saved = Self.decode(defaults.data(forKey: Self.key))
    }

    /// Decodes a saved list, skipping (not losing the whole list over) any entry that can't be read.
    static func decode(_ data: Data?) -> [DocumentTemplate] {
        guard let data, let items = try? JSONDecoder().decode([LossyTemplate].self, from: data) else { return [] }
        return items.compactMap(\.template)
    }

    private struct LossyTemplate: Decodable {
        let template: DocumentTemplate?
        init(from decoder: Decoder) throws { template = try? DocumentTemplate(from: decoder) }
    }

    @discardableResult
    func add(_ template: DocumentTemplate) -> DocumentTemplate {
        var t = template
        t.id = UUID()
        t.created = Date()
        t.name = Self.cleanName(t.name, fallback: t.sizeSummary)
        saved.insert(t, at: 0)
        save()
        return t
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[i].name = Self.cleanName(name, fallback: saved[i].name)
        save()
    }

    func remove(_ id: UUID) {
        saved.removeAll { $0.id == id }
        save()
    }

    private static func cleanName(_ name: String, fallback: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? fallback : String(n.prefix(80))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.key) }
    }
}
