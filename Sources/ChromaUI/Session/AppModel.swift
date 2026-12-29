// CONTRACT.
import ChromaCore
import ChromaIO
import ChromaTools
import Foundation
import Observation

public enum BackgroundContents: Hashable, Sendable {
    case white, black, transparent, backgroundColor
    case custom(RGBA)
}

/// Parameters for File ▸ New.
public struct NewDocumentSpec: Hashable, Sendable {
    public var name: String
    public var size: IntSize
    public var resolution: Double
    public var colorProfile: ColorProfile { workingProfile.legacyName ?? .sRGB }
    public var workingProfile: WorkingColorProfile
    public var background: BackgroundContents
    /// Contract (`ColorMode.swift`): `createDocument` applies these when it builds the document.
    public var colorMode: ColorMode = .rgb
    public var bitDepth: BitDepth = .eight
    public var pixelAspectRatio: PixelAspectRatio = .square

    public init(name: String = "Untitled-1", size: IntSize = IntSize(width: 1920, height: 1080), resolution: Double = 72,
                colorProfile: ColorProfile = .sRGB, background: BackgroundContents = .white,
                colorMode: ColorMode = .rgb, bitDepth: BitDepth = .eight, pixelAspectRatio: PixelAspectRatio = .square) {
        self.init(name: name, size: size, resolution: resolution, workingProfile: .system(colorProfile),
                  background: background, colorMode: colorMode, bitDepth: bitDepth, pixelAspectRatio: pixelAspectRatio)
    }

    public init(name: String, size: IntSize, resolution: Double, workingProfile: WorkingColorProfile,
                background: BackgroundContents, colorMode: ColorMode, bitDepth: BitDepth, pixelAspectRatio: PixelAspectRatio) {
        self.name = name; self.size = size; self.resolution = resolution
        self.workingProfile = workingProfile; self.background = background
        self.colorMode = colorMode; self.bitDepth = bitDepth; self.pixelAspectRatio = pixelAspectRatio
    }

    public struct Preset: Hashable, Sendable, Identifiable {
        public var id: String { name }
        public var name: String
        public var size: IntSize
        public var resolution: Double
    }
    public static let presets: [Preset] = [
        Preset(name: "Default (1920 × 1080)", size: IntSize(width: 1920, height: 1080), resolution: 72),
        Preset(name: "4K UHD", size: IntSize(width: 3840, height: 2160), resolution: 72),
        Preset(name: "Instagram Square", size: IntSize(width: 1080, height: 1080), resolution: 72),
        Preset(name: "Instagram Story", size: IntSize(width: 1080, height: 1920), resolution: 72),
        Preset(name: "US Letter (300 ppi)", size: IntSize(width: 2550, height: 3300), resolution: 300),
        Preset(name: "A4 (300 ppi)", size: IntSize(width: 2480, height: 3508), resolution: 300),
        Preset(name: "iPhone 17 Pro", size: IntSize(width: 1206, height: 2622), resolution: 460),
        Preset(name: "MacBook Pro 14\"", size: IntSize(width: 3024, height: 1964), resolution: 254),
        Preset(name: "Web Banner", size: IntSize(width: 1200, height: 628), resolution: 72),
    ]
}

/// Keep the resolved directory entry for the lifetime of an open file or a queued save.
/// A link can be redirected, and two hard links are separate destinations for atomic replacement.
nonisolated struct DocumentFile: Sendable {
    let url: URL
    /// What is there. It is taken before any read, so a change during the read counts as one.
    let record: FileRecord

    init(_ requested: URL) {
        // Ask a fresh URL for the spelling on disk, without reusing a resource value from a previous open.
        let file = URL(filePath: requested.path, directoryHint: .notDirectory)
        if let path = try? file.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
            url = URL(filePath: path, directoryHint: .notDirectory).resolvingSymlinksInPath()
        } else {
            // Some volumes don't supply a canonical path. For a new file, only its parent exists.
            let resolved = file.resolvingSymlinksInPath()
            url = resolved.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: resolved.lastPathComponent)
        }
        record = FileRecord(url)
    }

    @concurrent static func resolve(_ url: URL) async -> Self { Self(url) }
}

/// App-wide state shared by every window: open documents, tool options, colors, swatches.
@Observable
@MainActor
public final class AppModel {
    public static let shared: AppModel = {
        let app = AppModel(swatchDefaults: .standard)
        app.recordsRecentDocuments = true
        return app
    }()

    @ObservationIgnored private(set) var recordsRecentDocuments = false
    @ObservationIgnored var pendingFileOpens: [FileOpen] = []
    /// A file is being read or its page chooser is up. Files opened meanwhile wait in `pendingFileOpens`.
    @ObservationIgnored var isOpeningFile = false
    /// How many saves and exports failed. Quit compares it, because a failure has to be seen before the app goes away.
    @ObservationIgnored var failedWrites = 0
    /// Save attempts waiting for a PSB destination, keyed by write ID, with their session IDs.
    @ObservationIgnored var psbQuestions: [UUID: UUID] = [:]
    /// Visible in Start or the active document for the duration of a slow read.
    var openingMessage: String?

    public private(set) var sessions: [EditorSession] = []
    public var toolOptions = ToolOptions()
    public var foregroundColor = RGBA.black { didSet { foregroundRevision += 1 } }
    public var backgroundColor = RGBA.white { didSet { backgroundRevision += 1 } }
    /// Count the writes to each color, including writes of the same color (`ToolContext.swatchRevision`).
    @ObservationIgnored private(set) var foregroundRevision = 0
    @ObservationIgnored private(set) var backgroundRevision = 0
    /// The colors in `swatchStore`, in order.
    public var swatches: [RGBA] {
        get { swatchStore.colors }
        set { swatchStore.colors = newValue }
    }
    /// The Swatches panel's groups. Only the shared app keeps them in the person's defaults; another `AppModel` keeps
    /// them in the defaults it is given, or for its own lifetime.
    @ObservationIgnored private(set) lazy var swatchStore = SwatchStore(defaults: swatchDefaults)
    @ObservationIgnored private let swatchDefaults: UserDefaults?
    /// The Gradients panel's presets, kept where the swatches are.
    @ObservationIgnored private(set) lazy var gradientStore: GradientPresetStore =
        swatchDefaults === UserDefaults.standard ? .shared : GradientPresetStore(defaults: swatchDefaults)
    @ObservationIgnored var patternStore: PatternPresetStore?
    /// The catalog profiles the pickers list, and the Color Settings they remember located files in.
    /// Tests give an app its own library and settings.
    @ObservationIgnored lazy var profileLibrary: ProfileLibrary = .shared
    var colorSettings: ColorSettings { profileLibrary.settings }
    /// The Color panel's mode and the recent colors. In memory until the app delegate installs the stored ones.
    @ObservationIgnored var colorPanel = ColorPanelPreferences()
    /// Settings ▸ General. In memory until the app delegate installs the stored ones.
    var preferences = GeneralPreferences() { didSet { followPreferences() } }
    /// The scale the next document starts to print with: the last one used since the app opened.
    @ObservationIgnored var printOptions = PrintOptions()
    /// The pane the Settings window shows.
    var settingsPane = SettingsPane.general
    /// Set by the shell: shows the Settings window.
    @ObservationIgnored var openSettingsWindow: (() -> Void)?
    /// Layer ▸ Layer Style ▸ Copy Layer Style clipboard.
    public var copiedLayerStyle: LayerStyle? { didSet { copiedLayerStyleGrayProfile = nil } }
    @ObservationIgnored var copiedLayerStyleGrayProfile: WorkingColorProfile?
    /// Refreshes Paste availability across this app's windows after a clipboard write.
    var imageClipboardRevision = 0
    /// Tool selected in the palette (shared across windows).
    public var activeToolID: ToolID = .brush
    /// Set by the shell so models can open windows (e.g. after File ▸ New). Receives the session id.
    @ObservationIgnored public var openWindow: ((UUID) -> Void)? {
        didSet {
            guard let open = openWindow, !pendingWindows.isEmpty else { return }
            let ids = pendingWindows
            pendingWindows.removeAll()
            ids.forEach(open)
        }
    }
    /// Sessions created before the shell installed `openWindow` (e.g. files opened from Finder at launch).
    @ObservationIgnored private var pendingWindows: [UUID] = []

    /// Shows the window for `id`, or remembers it until the shell can open windows.
    public func showWindow(_ id: UUID) {
        if let open = openWindow { open(id) } else { pendingWindows.append(id) }
    }
    /// The document in the main window (what menu commands act on); nil when the start window or no
    /// document window is main. Maintained by the shell from window notifications.
    public internal(set) var activeSession: EditorSession? {
        didSet {
            // The tool may have changed in another window.
            if oldValue !== activeSession { activeSession?.refreshPathTransform() }
            guard let previous = oldValue, previous !== activeSession else { return }
            previous.pendingTool(for: .rotateView)?.commitPending(previous)
            (previous.pendingTool(for: .crop) as? CropTool)?.endStraightening(previous)
        }
    }
    /// Last tool used in each palette group (the slot shows it; the group's shortcut selects it).
    public var lastToolInGroup: [ToolID.Group: ToolID] = [:]
    /// Set by the shell: shows / hides the start window.
    @ObservationIgnored public var openStartWindow: (() -> Void)?
    @ObservationIgnored public var closeStartWindow: (() -> Void)?
    /// A document-less session that hosts dialogs presented from the start window (File ▸ New with no
    /// document open). It is never listed in `sessions`.
    @ObservationIgnored private var _startSession: EditorSession?
    public var startSession: EditorSession {
        if let s = _startSession { return s }
        let s = EditorSession(document: Document(size: IntSize(width: 1, height: 1)), name: "Start", app: self)
        _startSession = s
        return s
    }

    public convenience init() { self.init(swatchDefaults: nil) }

    init(swatchDefaults: UserDefaults?) {
        self.swatchDefaults = swatchDefaults
        followPreferences()
    }

    /// Gives every open document the history limit, and each new one as it is chosen.
    private func followPreferences() {
        let apply: (Int) -> Void = { [weak self] limit in self?.sessions.forEach { $0.setHistoryLimit(limit) } }
        preferences.onHistoryLimitChange = apply
        apply(preferences.historyLimit)
    }

    func showSettings(_ pane: SettingsPane) {
        settingsPane = pane
        openSettingsWindow?()
    }

    public func session(_ id: UUID) -> EditorSession? { sessions.first { $0.id == id } }

    @discardableResult
    public func createDocument(_ spec: NewDocumentSpec) -> EditorSession {
        if let reason = DocumentSizeLimit.reason(spec) {
            let target = activeSession ?? startSession
            target.showMessage(reason)
            return target
        }
        if spec.colorMode == .cmyk {
            do { return try createInkDocument(spec, profile: defaultInkProfile(depth: spec.bitDepth)) }
            catch {
                let target = activeSession ?? startSession
                target.showMessage(error.localizedDescription)
                return target
            }
        }
        let bg: RGBA?
        switch spec.background {
        case .white: bg = .white
        case .black: bg = .black
        case .transparent: bg = nil
        case .backgroundColor: bg = backgroundColor
        case .custom(let c): bg = c
        }
        let mode = spec.colorMode
        let depth = mode.clampedDepth(spec.bitDepth)
        let profile: WorkingColorProfile
        if mode == .grayscale, depth != .thirtyTwo {
            profile = spec.workingProfile.graySpace == nil ? .genericGray() : spec.workingProfile
            do { try profile.requireGray(.createDocument, depth: depth) }
            catch {
                let target = activeSession ?? startSession
                target.showMessage(error.localizedDescription)
                return target
            }
        } else {
            profile = spec.workingProfile.rgbRepresentation
        }
        let fill = bg.map { profile.graySpace?.chromeColor($0) ?? mode.constrained($0, in: profile.cgColorSpace) }
        var doc = Document(size: spec.size, resolution: spec.resolution, workingProfile: profile,
                           pixelFormat: mode.pixelFormat(for: depth), background: fill)
        doc.colorMode = mode
        doc.bitDepth = depth
        doc.pixelAspectRatio = spec.pixelAspectRatio.isValid ? spec.pixelAspectRatio : .square
        let s = EditorSession(document: doc, name: spec.name, app: self)
        if let fill, fill.a >= 1 {
            s.openingFill = try? doc.colorProfile.displayColor(fill)
        }
        return present(s)
    }

    /// The profile New Document opens with in CMYK: the Color Settings default, or Generic CMYK when that one isn't
    /// available on this Mac or can't be used.
    private func defaultInkProfile(depth: BitDepth) throws -> CMYKProfile {
        let depth = ColorMode.cmyk.clampedDepth(depth)
        if let option = profileLibrary.optionNow(colorSettings.profileID(for: .cmyk)), let ink = option.ink,
           ProfileGate.decide(option, action: .create(.cmyk, depth), subject: ProfileSubject(mode: .cmyk, depth: depth)).isAllowed {
            return ink
        }
        return try .generic()
    }

    /// The sessions already hold their resolved paths and records, so this lookup never consults the filesystem.
    /// The window that saves to a file comes before pages and other imports that were only read from it.
    /// A file that was moved since its window opened it still belongs to that window.
    func session(for file: DocumentFile) -> EditorSession? {
        let readers = sessions.filter { $0.fileURL?.path == file.url.path }
        return readers.first(where: \.canSaveInPlace) ?? readers.first
            ?? sessions.first { $0.canSaveInPlace && $0.fileRecord?.isSameFile(as: file.record) == true }
    }

    /// The windows whose Save writes to `url`, where `file` is. One of them can still know that file under an older name.
    /// Imports that were only read from it aren't among them, except `reader`.
    func owners(of url: URL, file: FileRecord, or reader: EditorSession? = nil) -> [EditorSession] {
        sessions.filter {
            ($0.canSaveInPlace || $0 === reader) && ($0.fileURL?.path == url.path || file.place != nil && $0.fileRecord?.place == file.place
                || $0.fileRecord?.isSameFile(as: file) == true)
        }
    }

    /// Shows the window that already has `file`.
    private func reopen(_ file: DocumentFile) -> EditorSession? {
        guard let existing = session(for: file) else { return nil }
        if let old = existing.fileURL, old.path != file.url.path, SaveFormat(url: old) == SaveFormat(url: file.url) {
            existing.setFile(file.url, record: existing.fileRecord?.moved(to: file.record.place))
        }
        showWindow(existing.id)
        return existing
    }

    /// Reads on the caller's thread. The app opens files with `openInBackground`.
    @discardableResult
    public func open(_ url: URL) throws -> EditorSession {
        let file = DocumentFile(url)
        if let existing = reopen(file) { return existing }
        let input = try Self.read(file.url, with: openingColors)
        return presentOpened(input.document, from: file.url, record: file.record, canSaveInPlace: input.canSaveInPlace,
                             losses: input.losses)
    }

    /// Opens the file at `url`, or shows its window when it is already open. The windows keep responding while it is read.
    func openInBackground(_ url: URL, colors: OpeningColors? = nil) async throws -> EditorSession {
        let colors = colors ?? openingColors
        return try await openInBackground(DocumentFile.resolve(url), colors: colors)
    }

    func openInBackground(_ file: DocumentFile, colors: OpeningColors) async throws -> EditorSession {
        if let existing = reopen(file) { return existing }
        let input = try await Task.detached(priority: .userInitiated) { try Self.read(file.url, with: colors) }.value
        if let existing = reopen(file) { return existing }
        return presentOpened(input.document, from: file.url, record: file.record, canSaveInPlace: input.canSaveInPlace,
                             losses: input.losses)
    }

    /// The color settings also give a file a profile where it had none.
    nonisolated private static func read(_ url: URL, with colors: OpeningColors)
        throws -> (document: Document, canSaveInPlace: Bool, losses: Set<PSDImportLoss>) {
        var losses: Set<PSDImportLoss> = []
        let input = try DocumentIO.readForEditing(from: url, labProfile: colors.labProfile, labConversion: colors.conversion) {
            losses = $0
        }
        return (colors.assumed.applied(to: input.document), input.canSaveInPlace, losses)
    }

    /// Opens a window for a document that was read from `url`.
    func presentOpened(_ document: Document, from url: URL, record: FileRecord? = nil, canSaveInPlace: Bool) -> EditorSession {
        presentOpened(document, from: url, record: record, canSaveInPlace: canSaveInPlace, losses: [])
    }

    private func presentOpened(_ document: Document, from url: URL, record: FileRecord?, canSaveInPlace: Bool,
                               losses: Set<PSDImportLoss>) -> EditorSession {
        let session = EditorSession(document: document, name: url.deletingPathExtension().lastPathComponent, app: self)
        session.psdImportLosses = losses
        session.setFile(url, record: canSaveInPlace ? record?.rememberingContents(at: url) : record)
        session.requiresSaveAs = !canSaveInPlace
        return present(session)
    }

    public func close(_ session: EditorSession) {
        session.stopRunningEdit()
        sessions.removeAll { $0 === session }
        if activeSession === session { activeSession = nil }
        if sessions.isEmpty { openStartWindow?() }
    }

    /// Opens a window for an already-built document (Image ▸ Duplicate, drag-outs).
    @discardableResult
    public func adopt(_ document: Document, name: String) -> EditorSession {
        present(EditorSession(document: document, name: name, app: self))
    }

    /// Registers a new session and opens its window.
    @discardableResult
    func present(_ session: EditorSession) -> EditorSession {
        sessions.append(session)
        showWindow(session.id)
        return session
    }

    /// File ▸ New: presents the New Document dialog on `session`'s window, or on the start window
    /// when no document is focused.
    public func presentNewDocument(from session: EditorSession?) {
        if let session, sessions.contains(where: { $0 === session }) {
            session.activeDialog = .newDocument
        } else {
            openStartWindow?()
            startSession.activeDialog = .newDocument
        }
    }

    public func swapColors() { swap(&foregroundColor, &backgroundColor) }
    public func resetColors() { foregroundColor = .black; backgroundColor = .white }

    public static let defaultSwatches: [RGBA] = [
        "FFFFFF", "D9D9D9", "A6A6A6", "737373", "404040", "000000",
        "FF3B30", "FF9500", "FFCC00", "34C759", "00C7BE", "30B0C7",
        "007AFF", "5856D6", "AF52DE", "FF2D55", "A2845E", "8E8E93",
    ].compactMap { RGBA(hex: $0) }
}
