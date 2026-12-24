import Foundation

/// A JSON list of presets. Keep the original defaults value until the first successful write
/// after an incomplete read, then retain it alongside earlier unreadable versions.
final class PresetStorage<Item: Codable> {
    private let defaults: UserDefaults?
    private let key: String
    private var unreadable: Any?

    init(_ key: String, defaults: UserDefaults?) {
        self.key = key
        self.defaults = defaults
    }

    /// Nil asks the panel to offer its defaults. An intentionally empty list stays empty.
    func load() -> [Item]? {
        guard let stored = defaults?.object(forKey: key) else { return nil }
        guard let data = stored as? Data, let entries = try? JSONDecoder().decode([PresetEntry<Item>].self, from: data) else {
            unreadable = stored
            return nil
        }
        let items = entries.compactMap(\.value)
        if items.count == entries.count { return items }
        unreadable = stored
        return items.isEmpty ? nil : items
    }

    func save(_ items: [Item]) {
        guard let defaults else { return }
        let encoder = JSONEncoder()
        // Keep nonfinite samples in the JSON but let a normal decoder skip that preset on reload.
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        guard let data = try? encoder.encode(items) else { return }
        if let unreadable {
            let backup = key + ".unreadable"
            defaults.set((defaults.array(forKey: backup) ?? []) + [unreadable], forKey: backup)
            self.unreadable = nil
        }
        defaults.set(data, forKey: key)
    }
}

nonisolated private struct PresetEntry<Item: Decodable>: Decodable {
    let value: Item?
    init(from decoder: any Decoder) throws { value = try? Item(from: decoder) }
}
