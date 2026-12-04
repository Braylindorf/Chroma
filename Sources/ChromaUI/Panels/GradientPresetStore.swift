import ChromaCore
import ChromaTools
import Foundation
import Observation

/// One saved gradient preset in the Gradients panel.
public struct GradientPresetItem: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var gradient: ChromaCore.Gradient
    public var isBuiltIn: Bool

    public init(id: UUID = UUID(), gradient: ChromaCore.Gradient, isBuiltIn: Bool = false) {
        self.id = id
        self.gradient = gradient
        self.isBuiltIn = isBuiltIn
    }
}

/// App-wide persisted store of gradient presets (built-in + user-saved).
@Observable
@MainActor
public final class GradientPresetStore {
    public static let shared = GradientPresetStore()

    public private(set) var presets: [GradientPresetItem] = []

    static let storageKey = "chroma.gradientPresets.v1"
    @ObservationIgnored private let defaults: UserDefaults?

    /// Without defaults, the presets last as long as the store.
    public init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([GradientPresetItem].self, from: data) {
            presets = decoded
        } else {
            presets = Self.defaultItems()
        }
    }

    public static func defaultItems() -> [GradientPresetItem] {
        GradientEditor.presets.enumerated().map { idx, g in
            GradientPresetItem(id: builtInID(UInt8(idx + 1)), gradient: g, isBuiltIn: true)
        }
    }

    private static func builtInID(_ n: UInt8) -> UUID {
        UUID(uuid: (0x43, 0x48, 0x52, 0x4D, 0x47, 0x52, 0x41, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, n))
    }

    /// Resolves the Gradient tool's currently active gradient (including foreground/background presets).
    public static func currentToolGradient(for app: AppModel) -> ChromaCore.Gradient {
        switch app.toolOptions.paint.gradientPreset {
        case .foregroundToBackground:
            return .twoColor(app.foregroundColor, app.backgroundColor, name: "Foreground to Background")
        case .foregroundToTransparent:
            return .twoColor(app.foregroundColor, app.foregroundColor.withAlpha(0), name: "Foreground to Transparent")
        case .blackToWhite:
            return .blackWhite
        case .custom:
            return app.toolOptions.paint.customGradient
        }
    }

    /// Applies `item` to the Gradient tool as its current gradient.
    public func apply(_ item: GradientPresetItem, to app: AppModel) {
        app.toolOptions.paint.gradientPreset = .custom
        app.toolOptions.paint.customGradient = item.gradient
    }

    /// Saves a gradient preset and persists the store.
    @discardableResult
    public func add(_ gradient: ChromaCore.Gradient, name: String? = nil) -> GradientPresetItem {
        var g = gradient
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { g.name = trimmed }
        }
        if g.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            g.name = nextDefaultName()
        }
        let item = GradientPresetItem(gradient: g, isBuiltIn: false)
        presets.append(item)
        save()
        return item
    }

    /// Renames the preset with `id` (ignores empty/whitespace-only names).
    public func rename(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[i].gradient.name = trimmed
        save()
    }

    /// Deletes the preset with `id`.
    public func delete(id: UUID) {
        let before = presets.count
        presets.removeAll { $0.id == id }
        if presets.count != before { save() }
    }

    /// Appends any missing built-in default presets without removing user-created ones.
    public func restoreDefaults() {
        let existing = Set(presets.map(\.id))
        let missing = Self.defaultItems().filter { !existing.contains($0.id) }
        guard !missing.isEmpty else { return }
        presets.insert(contentsOf: missing, at: 0)
        save()
    }

    public func nextDefaultName() -> String {
        let existing = Set(presets.map(\.gradient.name))
        var n = 1
        while existing.contains("Gradient \(n)") { n += 1 }
        return "Gradient \(n)"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(presets) {
            defaults?.set(data, forKey: Self.storageKey)
        }
    }
}
