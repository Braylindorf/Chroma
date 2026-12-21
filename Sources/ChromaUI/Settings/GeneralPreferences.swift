// App-wide preferences that belong to no tool or panel: the appearance, how document windows open and how many
// history steps a document keeps. Edited in Settings ▸ General.
import AppKit
import ChromaIO
import Observation

/// Settings ▸ General ▸ Appearance.
enum AppearanceChoice: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String {
        switch self { case .system: "System"; case .light: "Light"; case .dark: "Dark" }
    }
    /// What to give the app; nil follows macOS.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
    init?(stored: String?) {
        guard let choice = stored.flatMap({ Self(rawValue: $0.lowercased()) }) else { return nil }
        self = choice
    }
}

@Observable
@MainActor
final class GeneralPreferences {
    /// Permanent keys (docs/development.md, rule 8).
    enum Key {
        static let documentsAsTabs = "chroma.openDocumentsAsTabs"
        static let fillScreen = "chroma.openDocumentsFillScreen"
        /// Also the launch argument `-ChromaAppearance`.
        static let appearance = "ChromaAppearance"
        static let tiffCompression = "chroma.export.tiffCompression"
        static let exportMetadata = "chroma.export.metadata"
        static let historyLimit = "chroma.historyLimit"
    }
    static let appearanceVariable = "CHROMA_APPEARANCE"
    static let historyLimits = 10...500
    static let defaultHistoryLimit = 60

    /// A new document joins the front document window as a tab. Read when a window opens.
    var opensDocumentsAsTabs: Bool {
        didSet { if opensDocumentsAsTabs != oldValue { defaults?.set(opensDocumentsAsTabs, forKey: Key.documentsAsTabs) } }
    }
    /// Start and new document windows that aren't tabs fill the screen. Read when a window opens.
    var fillsScreen: Bool {
        didSet { if fillsScreen != oldValue { defaults?.set(fillsScreen, forKey: Key.fillScreen) } }
    }
    /// Lossless compression used by Export and Export Slices.
    var tiffCompression: TIFFCompression {
        didSet { if tiffCompression != oldValue { defaults?.set(tiffCompression.rawValue, forKey: Key.tiffCompression) } }
    }
    /// The metadata selection used by Export and Quick Export.
    var exportMetadata: ExportMetadata {
        didSet { if exportMetadata != oldValue { defaults?.set(exportMetadata.rawValue, forKey: Key.exportMetadata) } }
    }
    /// Sets what an export shares about the photo. Location goes along only when the person asked for it in that export.
    func share(in options: inout ExportOptions, includingLocation: Bool = false) {
        options.metadata = exportMetadata
        options.includeLocation = exportMetadata == .all && includingLocation
    }
    /// The appearance in use: the one Chroma was started with, or the saved choice.
    private(set) var appearance: AppearanceChoice
    /// The history entries each document keeps, in `historyLimits`.
    private(set) var historyLimit: Int

    /// Chroma was started with a fixed appearance (`CHROMA_APPEARANCE`, then `-ChromaAppearance`), which wins over
    /// the saved choice for as long as it runs.
    let isAppearanceForced: Bool
    var appearanceReason: String? { isAppearanceForced ? "Chroma was started with a fixed appearance." : nil }

    /// Called after a change, so it reaches what is already open.
    @ObservationIgnored var onAppearanceChange: ((AppearanceChoice) -> Void)?
    @ObservationIgnored var onHistoryLimitChange: ((Int) -> Void)?

    @ObservationIgnored private let defaults: UserDefaults?

    /// Nil `defaults` keeps everything in memory. `launchArguments` is the argument domain of the app's defaults.
    init(defaults: UserDefaults? = nil, environment: [String: String] = [:], launchArguments: [String: Any] = [:]) {
        self.defaults = defaults
        tiffCompression = defaults?.string(forKey: Key.tiffCompression).flatMap(TIFFCompression.init(rawValue:)) ?? .defaultChoice
        exportMetadata = defaults?.string(forKey: Key.exportMetadata).flatMap(ExportMetadata.init(rawValue:)) ?? .all
        opensDocumentsAsTabs = defaults?.object(forKey: Key.documentsAsTabs) as? Bool ?? true
        fillsScreen = defaults?.object(forKey: Key.fillScreen) as? Bool ?? true
        let forced = AppearanceChoice(stored: environment[Self.appearanceVariable])
            ?? AppearanceChoice(stored: launchArguments[Key.appearance] as? String)
        isAppearanceForced = forced != nil
        appearance = forced ?? AppearanceChoice(stored: defaults?.string(forKey: Key.appearance)) ?? .system
        historyLimit = (defaults?.object(forKey: Key.historyLimit) as? Int).map(Self.clampedHistoryLimit) ?? Self.defaultHistoryLimit
    }

    func setAppearance(_ choice: AppearanceChoice) {
        guard !isAppearanceForced, choice != appearance else { return }
        appearance = choice
        defaults?.set(choice.rawValue, forKey: Key.appearance)
        onAppearanceChange?(choice)
    }

    func setHistoryLimit(_ limit: Int) {
        let limit = Self.clampedHistoryLimit(limit)
        guard limit != historyLimit else { return }
        historyLimit = limit
        defaults?.set(limit, forKey: Key.historyLimit)
        onHistoryLimitChange?(limit)
    }

    private static func clampedHistoryLimit(_ n: Int) -> Int { min(max(n, historyLimits.lowerBound), historyLimits.upperBound) }
}

/// Where a document's new window goes.
enum DocumentWindowPlacement: Equatable {
    /// Into the tab group of the document window in front.
    case tab
    /// Its own window, filling the screen's usable area.
    case fillScreen
    /// Wherever macOS put it.
    case unchanged

    static func choose(asTabs: Bool, fillsScreen: Bool, isInTabGroup: Bool, hasDocumentWindow: Bool, isFullScreen: Bool) -> Self {
        if isInTabGroup { return .unchanged }
        if asTabs, hasDocumentWindow { return .tab }
        return fillsScreen && !isFullScreen ? .fillScreen : .unchanged
    }
}
