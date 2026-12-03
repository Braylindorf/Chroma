import Metal

/// Serial-executor cache for textures whose commands are submitted on the renderer's queue.
struct RenderTextureLRU<Key: Hashable, Value> {
    private struct Entry {
        let value: Value
        let bytes: Int
        var used: UInt64
    }

    let budget: Int
    private var entries: [Key: Entry] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0

    mutating func value(for key: Key) -> Value? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.used = clock
        entries[key] = entry
        return entry.value
    }

    mutating func store(_ value: Value, for key: Key, bytes cost: Int) {
        guard cost <= budget else { return }
        clock &+= 1
        let old = entries.updateValue(Entry(value: value, bytes: cost, used: clock), forKey: key)
        bytes += cost - (old?.bytes ?? 0)
    }

    mutating func trim() {
        guard bytes > budget else { return }
        for (key, entry) in entries.sorted(by: { $0.value.used < $1.value.used }) {
            entries[key] = nil
            bytes -= entry.bytes
            if bytes <= budget { break }
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}
