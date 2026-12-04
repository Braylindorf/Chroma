// Edit ▸ Color Settings: the app-wide default profile for each color mode and the default conversion options.
// New Document starts from these profiles, mode changes that need a destination use them, and a file that
// carries no profile gets them where `assumingColorSettings` can use them. Values are catalog entry and included press IDs, never ICC descriptions, so they keep
// meaning the same profile across macOS versions and locales.
import ChromaCore
import Foundation
import Observation
import PrismColorCatalog
import PrismColorCore

/// A profile file the person located for a catalog entry: a bookmark to follow it if it moves, and the path
/// it had. The resolver checks its bytes again every time it is used.
struct LocatedProfileFile: Codable, Equatable, Sendable {
    var path: String
    var bookmark: Data?

    init(_ url: URL) {
        path = url.path
        bookmark = try? url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// The file's current location: the bookmark when it still resolves, otherwise the remembered path.
    var url: URL {
        if let bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  relativeTo: nil, bookmarkDataIsStale: &stale) {
                return url
            }
        }
        return URL(fileURLWithPath: path)
    }
}

@Observable
@MainActor
final class ColorSettings {
    static let shared = ColorSettings(defaults: .standard)

    /// Permanent keys (docs/development.md, rule 8).
    enum Key {
        static let rgbProfile = "chroma.colorSettings.rgbProfile"
        static let grayProfile = "chroma.colorSettings.grayProfile"
        static let cmykProfile = "chroma.colorSettings.cmykProfile"
        static let intent = "chroma.colorSettings.intent"
        static let blackPointCompensation = "chroma.colorSettings.blackPointCompensation"
        static let locatedProfiles = "chroma.colorSettings.locatedProfiles"
    }

    /// The factory defaults: sRGB, Generic Gray Gamma 2.2 (the macOS gray Chroma has always assumed), and the
    /// macOS Generic CMYK that is present on every Mac.
    static let factoryProfiles: [ProfileColorModel: String] = [
        .rgb: "rgb.srgb", .gray: "system.gray-22", .cmyk: "system.cmyk",
    ]

    @ObservationIgnored let defaults: UserDefaults
    private(set) var profileIDs: [ProfileColorModel: String]
    var intent: RenderingIntent {
        didSet { defaults.set(Self.name(intent), forKey: Key.intent) }
    }
    var compensateBlack: Bool {
        didSet { defaults.set(compensateBlack, forKey: Key.blackPointCompensation) }
    }
    private(set) var locatedFiles: [String: LocatedProfileFile]
    @ObservationIgnored private var resolvedDefaults: [String: ICCProfile?] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var ids = Self.factoryProfiles
        for (model, key) in [(ProfileColorModel.rgb, Key.rgbProfile), (.gray, Key.grayProfile), (.cmyk, Key.cmykProfile)] {
            if let id = defaults.string(forKey: key), Self.model(of: id) == model { ids[model] = id }
        }
        profileIDs = ids
        intent = defaults.string(forKey: Key.intent).flatMap(Self.intent(named:)) ?? .relativeColorimetric
        compensateBlack = defaults.object(forKey: Key.blackPointCompensation) as? Bool ?? true
        locatedFiles = defaults.data(forKey: Key.locatedProfiles)
            .flatMap { try? JSONDecoder().decode([String: LocatedProfileFile].self, from: $0) } ?? [:]
    }

    /// The color model of a catalog entry or an included press profile; nil for an ID Chroma doesn't list.
    static func model(of id: String) -> ProfileColorModel? {
        IncludedPress.entry(id: id) == nil ? ProfileCatalog.entry(id: id)?.colorModel : .cmyk
    }

    /// The default catalog entry ID for RGB, gray or CMYK.
    func profileID(for model: ProfileColorModel) -> String {
        profileIDs[model] ?? Self.factoryProfiles[model] ?? "rgb.srgb"
    }

    func setProfileID(_ id: String, for model: ProfileColorModel) {
        guard Self.model(of: id) == model, profileIDs[model] != id else { return }
        profileIDs[model] = id
        let key = switch model {
        case .gray: Key.grayProfile
        case .cmyk: Key.cmykProfile
        default: Key.rgbProfile
        }
        defaults.set(id, forKey: key)
    }

    /// The conversion options the dialogs preselect and mode changes use.
    var conversion: InkConversionSettings { InkConversionSettings(intent: intent, compensateBlack: compensateBlack) }

    func resetToDefaults() {
        for model in [ProfileColorModel.rgb, .gray, .cmyk] { setProfileID(Self.factoryProfiles[model]!, for: model) }
        intent = .relativeColorimetric
        compensateBlack = true
    }

    // MARK: Located files

    func rememberFile(_ url: URL, for entryID: String) {
        locatedFiles[entryID] = LocatedProfileFile(url)
        resolvedDefaults = [:]
        saveLocated()
    }

    func forgetFile(for entryID: String) {
        guard locatedFiles.removeValue(forKey: entryID) != nil else { return }
        resolvedDefaults = [:]
        saveLocated()
    }

    private func saveLocated() {
        if let data = try? JSONEncoder().encode(locatedFiles) { defaults.set(data, forKey: Key.locatedProfiles) }
    }

    // MARK: Resolving one default without the whole catalog

    /// The bytes of the default for `model` (the linear-light variant at 32 bits for RGB), or nil when this Mac
    /// doesn't have them. Doesn't index the installed profiles: generated, macOS and included profiles need no
    /// files, and a press entry uses the file the person located. Cached until a setting changes.
    func resolvedDefault(for model: ProfileColorModel, depth: BitDepth = .eight) -> ICCProfile? {
        var id = profileID(for: model)
        if depth == .thirtyTwo, model == .rgb, !id.hasSuffix(".linear"),
           let linear = try? ProfileCatalog.entry(id: id)?.linearVariant() {
            id = linear.id
        }
        let located = locatedFiles[id]
        let key = id + "|" + (located?.path ?? "")
        if let cached = resolvedDefaults[key] { return cached }
        if let press = IncludedPress.entry(id: id) {
            let icc = try? press.icc()
            resolvedDefaults[key] = .some(icc)
            return icc
        }
        guard let entry = ProfileCatalog.entry(id: id) else { return nil }
        let resolver = CatalogResolver(files: [])
        var resolution = resolver.resolve(entry)
        if case .unavailable = resolution.availability, let located {
            resolution = resolver.resolve(entry, locatedAt: located.url)
        }
        let icc = resolution.availableICC
        resolvedDefaults[key] = .some(icc)
        return icc
    }

    // MARK: Intent names

    static func name(_ intent: RenderingIntent) -> String {
        switch intent {
        case .perceptual: "perceptual"
        case .relativeColorimetric: "relativeColorimetric"
        case .saturation: "saturation"
        case .absoluteColorimetric: "absoluteColorimetric"
        }
    }

    static func intent(named name: String) -> RenderingIntent? {
        RenderingIntent.allCases.first { Self.name($0) == name }
    }

    /// The menu title.
    static func title(_ intent: RenderingIntent) -> String {
        switch intent {
        case .perceptual: "Perceptual"
        case .relativeColorimetric: "Relative Colorimetric"
        case .saturation: "Saturation"
        case .absoluteColorimetric: "Absolute Colorimetric"
        }
    }

    /// One plain sentence about what the intent does, for help tags.
    static func help(_ intent: RenderingIntent) -> String {
        switch intent {
        case .perceptual: "Compresses all colors to fit, keeping their relationships. Good for photos with many out-of-range colors."
        case .relativeColorimetric: "Keeps colors that fit exactly and moves the rest to the nearest color that fits. The usual choice."
        case .saturation: "Keeps colors vivid at the cost of accuracy. Meant for charts and graphics."
        case .absoluteColorimetric: "Like Relative, but also simulates the paper or screen white. Meant for proofing."
        }
    }
}
