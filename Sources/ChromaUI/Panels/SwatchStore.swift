import ChromaCore
import Foundation
import Observation

/// One swatch: an sRGB color (see `InterfaceColors`) with a name. Its numbers may lie outside 0...1.
nonisolated public struct SwatchItem: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var color: RGBA
    public var name: String

    /// A blank name becomes the color's hex.
    public init(id: UUID = UUID(), color: RGBA, name: String = "") {
        self.id = id
        self.color = color
        self.name = name.isEmpty ? Self.hexName(color) : name
    }

    static func hexName(_ color: RGBA) -> String { "#\(color.hex)" }

    /// The name and the hex, once when the hex is the name.
    var title: String {
        let hex = Self.hexName(color)
        return name == hex ? hex : "\(name), \(hex)"
    }
}

/// A named run of swatches in the Swatches panel.
nonisolated public struct SwatchGroup: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isExpanded: Bool
    public var swatches: [SwatchItem]

    public init(id: UUID = UUID(), name: String, isExpanded: Bool = true, swatches: [SwatchItem] = []) {
        self.id = id
        self.name = name
        self.isExpanded = isExpanded
        self.swatches = swatches
    }
}

/// App-wide persisted store of swatches in ordered groups (built-in defaults + the person's own).
@Observable
@MainActor
public final class SwatchStore {
    public private(set) var groups: [SwatchGroup]

    static let storageKey = "chroma.swatchPresets.v1"
    /// Earlier contents of `storageKey` that could not be read in full, oldest first.
    static let unreadableKey = "chroma.swatchPresets.v1.unreadable"

    /// The swatch being dragged in any window's panel. Only the drop reads it.
    @ObservationIgnored var draggedID: SwatchItem.ID?

    @ObservationIgnored private let defaults: UserDefaults?
    /// Stored data that was not read in full. The first save moves it aside, so launching alone writes nothing.
    @ObservationIgnored private var unreadable: Any?

    /// Without `defaults` the swatches last as long as the store.
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        let stored = defaults?.object(forKey: Self.storageKey)
        let (read, isComplete) = (stored as? Data).flatMap(Self.decode) ?? (nil, stored == nil)
        groups = read ?? [Self.defaultGroup]
        if !isComplete { unreadable = stored }
    }

    // MARK: Defaults

    static var defaultGroup: SwatchGroup {
        let names = ["White", "15% Gray", "35% Gray", "55% Gray", "75% Gray", "Black",
                     "Red", "Orange", "Yellow", "Green", "Mint", "Teal",
                     "Blue", "Indigo", "Purple", "Pink", "Brown", "Gray"]
        return SwatchGroup(id: builtInID(0), name: "Defaults", swatches: zip(AppModel.defaultSwatches, names).enumerated().map { i, swatch in
            SwatchItem(id: builtInID(UInt8(i + 1)), color: swatch.0, name: swatch.1)
        })
    }

    private static func builtInID(_ n: UInt8) -> UUID {
        UUID(uuid: (0x43, 0x48, 0x52, 0x4D, 0x53, 0x57, 0x41, 0x54, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, n))
    }

    private var missingDefaults: Set<SwatchItem.ID> {
        Set(Self.defaultGroup.swatches.map(\.id)).subtracting(groups.lazy.flatMap(\.swatches).map(\.id))
    }

    var hasAllDefaults: Bool { missingDefaults.isEmpty }

    /// Adds back the defaults that were deleted, each after the default it followed, and leaves every other swatch alone.
    public func restoreDefaults() {
        let missing = missingDefaults, source = Self.defaultGroup
        guard !missing.isEmpty else { return }
        var changed = groups
        if !changed.contains(where: { $0.id == source.id }) {
            changed.insert(SwatchGroup(id: source.id, name: source.name), at: 0)
        }
        guard let g = changed.firstIndex(where: { $0.id == source.id }) else { return }
        changed[g].isExpanded = true
        var slot = 0
        for swatch in source.swatches {
            if missing.contains(swatch.id) { changed[g].swatches.insert(swatch, at: slot); slot += 1 }
            else if let i = changed[g].swatches.firstIndex(where: { $0.id == swatch.id }) { slot = i + 1 }
        }
        groups = changed
        save()
    }

    // MARK: Swatches

    public func swatch(_ id: SwatchItem.ID) -> SwatchItem? { location(of: id).map { groups[$0.group].swatches[$0.index] } }

    func location(of id: SwatchItem.ID) -> (group: Int, index: Int)? {
        for (g, group) in groups.enumerated() {
            if let i = group.swatches.firstIndex(where: { $0.id == id }) { return (g, i) }
        }
        return nil
    }

    /// Adds a swatch at the end of the last group and opens it. A blank name becomes the color's hex.
    @discardableResult
    public func add(_ color: RGBA, name: String = "") -> SwatchItem {
        let item = SwatchItem(color: color, name: Self.trimmed(name))
        var changed = groups
        if changed.isEmpty { changed.append(SwatchGroup(name: Self.nextGroupName(in: changed))) }
        changed[changed.count - 1].swatches.append(item)
        changed[changed.count - 1].isExpanded = true
        groups = changed
        save()
        return item
    }

    /// Renames a swatch (ignores blank names).
    public func rename(_ id: SwatchItem.ID, to newName: String) {
        let name = Self.trimmed(newName)
        guard !name.isEmpty, let at = location(of: id), groups[at.group].swatches[at.index].name != name else { return }
        groups[at.group].swatches[at.index].name = name
        save()
    }

    public func delete(_ id: SwatchItem.ID) {
        guard let at = location(of: id) else { return }
        groups[at.group].swatches.remove(at: at.index)
        save()
    }

    /// Moves a swatch in front of the swatch at `index` in a group as it stands, or to its end.
    public func move(_ id: SwatchItem.ID, to groupID: SwatchGroup.ID, at index: Int? = nil) {
        guard let from = location(of: id), let g = groups.firstIndex(where: { $0.id == groupID }) else { return }
        var slot = clamp(index ?? groups[g].swatches.count, 0, groups[g].swatches.count)
        if g == from.group, slot > from.index { slot -= 1 }
        guard g != from.group || slot != from.index else { return }
        var changed = groups
        changed[g].swatches.insert(changed[from.group].swatches.remove(at: from.index), at: slot)
        groups = changed
        save()
    }

    // MARK: Groups

    /// Adds an empty group at the end. A blank name becomes `nextGroupName`.
    @discardableResult
    public func addGroup(name: String = "") -> SwatchGroup {
        let name = Self.trimmed(name)
        let group = SwatchGroup(name: name.isEmpty ? nextGroupName : name)
        groups.append(group)
        save()
        return group
    }

    /// Renames a group (ignores blank names).
    public func renameGroup(_ id: SwatchGroup.ID, to newName: String) {
        let name = Self.trimmed(newName)
        guard !name.isEmpty, let g = groups.firstIndex(where: { $0.id == id }), groups[g].name != name else { return }
        groups[g].name = name
        save()
    }

    /// Deletes a group and its swatches.
    public func deleteGroup(_ id: SwatchGroup.ID) {
        guard let g = groups.firstIndex(where: { $0.id == id }) else { return }
        groups.remove(at: g)
        save()
    }

    public func setExpanded(_ expanded: Bool, group id: SwatchGroup.ID) {
        guard let g = groups.firstIndex(where: { $0.id == id }), groups[g].isExpanded != expanded else { return }
        groups[g].isExpanded = expanded
        save()
    }

    public var nextGroupName: String { Self.nextGroupName(in: groups) }

    private static func nextGroupName(in groups: [SwatchGroup]) -> String {
        let existing = Set(groups.map(\.name))
        var n = 1
        while existing.contains("Group \(n)") { n += 1 }
        return "Group \(n)"
    }

    private static func trimmed(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Colors

    /// Every swatch's color in order (`AppModel.swatches`). Writing it keeps the groups and the name of each color
    /// that stays. A color added at the end joins the last group, and one added elsewhere joins the group it lands in.
    var colors: [RGBA] {
        get { groups.flatMap { $0.swatches.map(\.color) } }
        set {
            let old = groups.enumerated().flatMap { g, group in group.swatches.map { (group: g, swatch: $0) } }
            var first = 0
            while first < min(old.count, newValue.count), old[first].swatch.color == newValue[first] { first += 1 }
            var kept = 0
            while kept < min(old.count, newValue.count) - first,
                  old[old.count - 1 - kept].swatch.color == newValue[newValue.count - 1 - kept] { kept += 1 }
            let replaced = old[first..<(old.count - kept)], added = newValue[first..<(newValue.count - kept)]
            guard !replaced.isEmpty || !added.isEmpty else { return }

            var changed = groups
            if changed.isEmpty { changed.append(SwatchGroup(name: nextGroupName)) }
            let end = replaced.last?.group ?? (first < old.count ? old[first].group : changed.count - 1)
            var spare = Dictionary(grouping: replaced.map(\.swatch), by: \.color)
            var placed = Array(old[..<first])
            for (i, color) in zip(added.indices, added) {
                let reused = spare[color]?.isEmpty == false ? spare[color]?.removeFirst() : nil
                placed.append((i < replaced.endIndex ? old[i].group : end, reused ?? SwatchItem(color: color)))
            }
            placed += old[(old.count - kept)...]
            for g in changed.indices { changed[g].swatches = [] }
            for (g, swatch) in placed { changed[g].swatches.append(swatch) }
            groups = changed
            save()
        }
    }

    // MARK: Storage

    private struct Stored: Codable { var groups: [SwatchGroup] }

    private func save() {
        guard let defaults else { return }
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        guard let data = try? encoder.encode(Stored(groups: groups)) else { return }
        if let unreadable {
            defaults.set((defaults.array(forKey: Self.unreadableKey) ?? []) + [unreadable], forKey: Self.unreadableKey)
            self.unreadable = nil
        }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// The groups in `data` without what can't be read, nil when that leaves none, and whether everything was read.
    /// Nil when it isn't a list of groups.
    private static func decode(_ data: Data) -> (groups: [SwatchGroup]?, isComplete: Bool)? {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        guard let stored = try? decoder.decode(ReadFile.self, from: data) else { return nil }
        var isComplete = true, used: Set<UUID> = []
        /// An ID that is missing, or taken by an earlier entry, gets a new one.
        func unique(_ id: UUID?) -> UUID {
            let id = id.flatMap { used.contains($0) ? nil : $0 } ?? UUID()
            used.insert(id)
            return id
        }
        let groups = stored.groups.compactMap { entry -> SwatchGroup? in
            guard let group = entry.value else { isComplete = false; return nil }
            if group.id == nil || group.name == nil || group.isExpanded == nil || group.swatches == nil { isComplete = false }
            let swatches = (group.swatches ?? []).compactMap { entry -> SwatchItem? in
                guard let swatch = entry.value else { isComplete = false; return nil }
                if swatch.id == nil || swatch.name == nil { isComplete = false }
                return SwatchItem(id: unique(swatch.id), color: swatch.color, name: trimmed(swatch.name ?? ""))
            }
            let name = trimmed(group.name ?? "")
            return SwatchGroup(id: unique(group.id), name: name.isEmpty ? "Swatches" : name, isExpanded: group.isExpanded ?? true, swatches: swatches)
        }
        return (groups.isEmpty && !isComplete ? nil : groups, isComplete)
    }
}

// What is read back: each entry on its own, so one that is damaged doesn't take the others with it.

nonisolated private struct Entry<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

nonisolated private struct ReadFile: Decodable { var groups: [Entry<ReadGroup>] }

nonisolated private struct ReadGroup: Decodable {
    var id: UUID?
    var name: String?
    var isExpanded: Bool?
    /// Nil when this isn't a list.
    var swatches: [Entry<ReadSwatch>]?

    private enum CodingKeys: CodingKey { case id, name, isExpanded, swatches }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decode(UUID.self, forKey: .id)
        name = try? c.decode(String.self, forKey: .name)
        isExpanded = try? c.decode(Bool.self, forKey: .isExpanded)
        swatches = try? c.decode([Entry<ReadSwatch>].self, forKey: .swatches)
    }
}

nonisolated private struct ReadSwatch: Decodable {
    var id: UUID?
    var color: RGBA
    var name: String?

    private enum CodingKeys: CodingKey { case id, color, name }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        color = try c.decode(RGBA.self, forKey: .color)
        id = try? c.decode(UUID.self, forKey: .id)
        name = try? c.decode(String.self, forKey: .name)
    }
}
