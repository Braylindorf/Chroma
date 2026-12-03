// Every catalog profile as resolved on this Mac, for the profile pickers. Resolving reads the installed ColorSync
// folders and builds dozens of ICC payloads, so it runs once off the main thread and publishes a small value; a
// picker shows its rows as soon as they arrive. Located files come from Color Settings and are checked again.
import ChromaCore
import Foundation
import Observation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore

/// One catalog entry as it stands on this Mac (or an ICC file the person loaded), with the Chroma profile value
/// the session commands take.
struct ProfileOption: Identifiable, Sendable {
    let id: String
    let name: String
    let model: ProfileColorModel
    /// The catalog entry; nil for a file the person loaded with Load Profile File….
    let entry: CatalogEntry?
    /// How the catalog entry resolved on this Mac; nil for a loaded file.
    let resolution: ProfileResolution?
    /// The exact bytes, when available.
    let icc: ICCProfile?
    /// The file the bytes came from, if any.
    let file: URL?
    /// The RGB or gray profile built from the resolved bytes (nil for CMYK or when unavailable).
    let working: WorkingColorProfile?
    /// The CMYK profile built from the resolved bytes.
    let ink: CMYKProfile?
    /// Why a building step failed even though the catalog resolved bytes.
    let buildProblem: String?
    /// The file remembered in Color Settings no longer resolves.
    let rememberedFileProblem: String?
    /// The press profile that ships with Chroma, for one of those.
    var included: IncludedPress? = nil

    var isAvailable: Bool { icc != nil && buildProblem == nil }
    var digest: String? { icc?.digest }
    /// Listed for everyone under a permanent ID, so Color Settings can save it.
    var isCatalogEntry: Bool { entry != nil || included != nil }
    var printingCondition: String? { entry?.printingCondition ?? included?.condition }
    var recovery: ProfileRecovery {
        if case .unavailable(_, let recovery)? = resolution?.availability { return recovery }
        return .none
    }

    /// Resolves and builds one option. Runs off the main thread.
    nonisolated static func make(_ entry: CatalogEntry, resolver: CatalogResolver, located: URL?) -> ProfileOption {
        var resolution = resolver.resolve(entry)
        var rememberedProblem: String?
        if let located {
            var needsFile = false
            switch resolution.availability {
            case .unavailable(_, .locateFile), .unavailable(_, .chooseFile): needsFile = true
            default: break
            }
            if needsFile {
                let chosen = resolver.resolve(entry, locatedAt: located)
                if case .available = chosen.availability { resolution = chosen }
                else { rememberedProblem = "The file you located before can’t be used: \(located.path)" }
            }
        }
        return build(resolution, rememberedProblem: rememberedProblem)
    }

    nonisolated static func build(_ resolution: ProfileResolution, rememberedProblem: String? = nil) -> ProfileOption {
        var icc: ICCProfile?
        var file: URL?
        if case .available(let bytes, let url) = resolution.availability { icc = bytes; file = url }
        let (working, ink, problem) = profiles(icc, model: resolution.entry.colorModel)
        return ProfileOption(id: resolution.entry.id, name: resolution.entry.commonName, model: resolution.entry.colorModel,
                             entry: resolution.entry, resolution: resolution, icc: icc, file: file, working: working,
                             ink: ink, buildProblem: problem, rememberedFileProblem: rememberedProblem)
    }

    /// An ICC file that isn't one of the catalog's entries. The engine checks it like any other profile.
    nonisolated static func file(_ url: URL) throws -> ProfileOption {
        try bytes(Data(contentsOf: url), file: url)
    }

    /// Profile bytes that aren't a catalog entry (a loaded file, a saved template's own profile).
    nonisolated static func bytes(_ data: Data, file: URL? = nil) throws -> ProfileOption {
        let icc = try ICCProfile(bytes: data)
        let (working, ink, problem) = profiles(icc, model: icc.colorModel)
        if let problem { throw ColorError(problem) }
        let name = ink?.name ?? working?.displayName ?? icc.description ?? file?.deletingPathExtension().lastPathComponent ?? "Profile"
        return ProfileOption(id: "file:" + icc.digest, name: name, model: icc.colorModel, entry: nil, resolution: nil,
                             icc: icc, file: file, working: working, ink: ink, buildProblem: nil, rememberedFileProblem: nil)
    }

    nonisolated static func included(_ press: IncludedPress, icc: ICCProfile) -> ProfileOption {
        let (_, ink, problem) = profiles(icc, model: .cmyk)
        return ProfileOption(id: press.id, name: press.name, model: .cmyk, entry: nil, resolution: nil, icc: icc, file: nil,
                             working: nil, ink: ink, buildProblem: problem, rememberedFileProblem: nil, included: press)
    }

    private nonisolated static func profiles(_ icc: ICCProfile?, model: ProfileColorModel)
        -> (WorkingColorProfile?, CMYKProfile?, String?) {
        guard let icc else { return (nil, nil, nil) }
        do {
            switch model {
            case .cmyk: return (nil, try CMYKProfile(bytes: icc.bytes, origin: .assigned), nil)
            case .rgb, .gray: return (try WorkingColorProfile(bytes: icc.bytes, origin: .assigned), nil, nil)
            default: throw ColorError("Chroma uses RGB, Grayscale and CMYK profiles.")
            }
        } catch { return (nil, nil, error.localizedDescription) }
    }
}

@Observable
@MainActor
final class ProfileLibrary {
    static let shared = ProfileLibrary(settings: .shared)

    let settings: ColorSettings
    /// Every catalog entry and each generated entry's linear-light variant, in catalog order, then Chroma's own
    /// press profiles, then the files loaded with Load Profile File… this session.
    private(set) var options: [ProfileOption] = []
    private(set) var isReady = false
    @ObservationIgnored private var resolver: CatalogResolver?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// The installed files to index; nil scans the ColorSync folders (tests pass their own).
    @ObservationIgnored private let files: [URL]?
    @ObservationIgnored private var index: [String: Int] = [:]
    @ObservationIgnored private var early: [String: ProfileOption] = [:]
    @ObservationIgnored private var names: [String: String] = [:]

    /// The familiar catalog name for exact profile bytes ("ProPhoto RGB" rather than the generated ICC's own
    /// description), once the catalog is resolved.
    func familiarName(digest: String) -> String? { names[digest] }

    init(settings: ColorSettings, files: [URL]? = nil) {
        self.settings = settings
        self.files = files
    }

    /// Every entry the pickers list, with the linear-light variants generated entries offer for 32 bits.
    nonisolated static var entries: [CatalogEntry] {
        let base = ProfileCatalog.entries
        let linear = base.compactMap { try? $0.linearVariant() }
        return base + linear
    }

    /// Starts resolving off the main thread, once. Views call this when they appear.
    func load() {
        guard loading == nil else { return }
        let located = settings.locatedFiles.mapValues(\.url)
        let files = self.files
        loading = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                let resolver = CatalogResolver(
                    files: files ?? InstalledProfile.all(.cmyk, discovery: .colorSyncOnly).map(\.url))
                let options = Self.entries.map { ProfileOption.make($0, resolver: resolver, located: located[$0.id]) }
                    + IncludedPress.all.map { $0.option() }
                return (resolver, options)
            }.value
            self?.publish(resolver: built.0, options: built.1)
        }
    }

    /// Waits until the catalog is resolved (tests, and commands that need the full list).
    func ready() async {
        load()
        await loading?.value
    }

    /// Resolves again after the installed profiles changed.
    func reload() {
        loading?.cancel()
        loading = nil
        load()
    }

    private func publish(resolver: CatalogResolver, options catalog: [ProfileOption]) {
        self.resolver = resolver
        // Files loaded before the catalog arrived stay listed unless they turn out to be catalog entries.
        let digests = Set(catalog.compactMap(\.digest))
        let options = catalog + self.options.filter { !$0.isCatalogEntry && !digests.contains($0.digest ?? "") }
        index = Dictionary(options.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        names = Dictionary(catalog.compactMap { o in o.digest.map { ($0, o.name) } }, uniquingKeysWith: { a, _ in a })
        self.options = options
        early = [:]
        isReady = true
        // Open documents show familiar names from now on.
        if self === ProfileLibrary.shared {
            for session in AppModel.shared.sessions {
                _ = session.layerRows.update(from: session.document, paintTarget: session.paintTarget)
            }
        }
    }

    /// The option for `id` right now: the resolved one when the catalog is ready, otherwise this entry alone.
    /// Generated, macOS and included profiles need no file index, and a press entry uses the file Color Settings remembers,
    /// so a dialog can show and use its default before the full list arrives.
    func optionNow(_ id: String) -> ProfileOption? {
        if let option = option(id) { return option }
        guard !isReady else { return nil }
        if let cached = early[id] { return cached }
        if let press = IncludedPress.entry(id: id) {
            let option = press.option()
            early[id] = option
            return option
        }
        guard let entry = ProfileCatalog.entry(id: id) else { return nil }
        let option = ProfileOption.make(entry, resolver: CatalogResolver(files: []), located: settings.locatedFiles[id]?.url)
        early[id] = option
        return option
    }

    /// Lists profile bytes that aren't a catalog entry (a saved template's profile) and returns the option to
    /// select: the catalog entry with the same bytes when there is one.
    @discardableResult
    func adopt(_ option: ProfileOption) -> ProfileOption {
        if let digest = option.digest, let match = self.option(digest: digest), match.isCatalogEntry { return match }
        if let i = index[option.id] { return options[i] }
        index[option.id] = options.count
        options.append(option)
        return option
    }

    func option(_ id: String) -> ProfileOption? { index[id].map { options[$0] } }

    func options(for model: ProfileColorModel) -> [ProfileOption] { options.filter { $0.model == model } }

    /// Checks a file the person chose for `id` off the main thread. When the resolver accepts it the option
    /// becomes available and Color Settings remembers the file; otherwise the returned option says why.
    @discardableResult
    func locate(_ id: String, at url: URL) async -> ProfileOption? {
        await ready()
        guard let resolver, let entry = option(id)?.entry else { return nil }
        let located = await Task.detached(priority: .userInitiated) {
            ProfileOption.build(resolver.resolve(entry, locatedAt: url))
        }.value
        if located.isAvailable {
            settings.rememberFile(url, for: id)
            if let i = index[id] { options[i] = located }
        }
        return located
    }

    /// Reads an ICC file that isn't in the catalog and lists it (until the app quits) under Other Files.
    func load(file url: URL) async throws -> ProfileOption {
        await ready()
        let option = try await Task.detached(priority: .userInitiated) { try ProfileOption.file(url) }.value
        return adopt(option)
    }

    /// The catalog entry an embedded profile matches, for naming it in pickers. The document keeps its bytes.
    func entry(matching icc: ICCProfile) async -> CatalogEntry? {
        await ready()
        guard let resolver else { return nil }
        return await Task.detached(priority: .userInitiated) { resolver.entry(matching: icc) }.value
    }

    /// The option holding exactly these bytes, if any (a document's current profile, a template's profile).
    func option(digest: String) -> ProfileOption? { options.first { $0.digest == digest } }
}
