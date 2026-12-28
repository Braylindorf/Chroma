import Metal

/// Serial-executor cache for textures whose commands are submitted on the renderer's queue.
struct RenderTextureLRU<Key: Hashable, Value> {
    private struct Entry {
        let value: Value
        let bytes: Int
        var older: Key?
        var newer: Key?
    }

    let budget: Int
    private var entries: [Key: Entry] = [:]
    private var bytes = 0
    private var oldest: Key? = nil
    private var newest: Key? = nil

    mutating func value(for key: Key) -> Value? {
        guard let entry = entries[key] else { return nil }
        if entry.newer != nil { makeNewest(key, entry) }
        return entry.value
    }

    mutating func store(_ value: Value, for key: Key, bytes cost: Int) {
        guard cost <= budget else { return }
        let old = entries[key]
        bytes += cost - (old?.bytes ?? 0)
        makeNewest(key, Entry(value: value, bytes: cost, older: old?.older, newer: old?.newer))
    }

    // Link keys rather than texture references so copies keep independent recency.
    private mutating func makeNewest(_ key: Key, _ entry: Entry) {
        if let newer = entry.newer {
            entries[newer]?.older = entry.older
            if let older = entry.older { entries[older]?.newer = newer }
            else { oldest = newer }
        } else if newest == key {
            entries[key] = entry
            return
        }
        if let newest { entries[newest]?.newer = key }
        else { oldest = key }
        entries[key] = Entry(value: entry.value, bytes: entry.bytes, older: newest)
        newest = key
    }

    /// Keep bindings until submission. A small dab generally replaces only a
    /// handful of tiles even when the pyramid holds thousands of textures.
    mutating func trim() {
        while bytes > budget, let key = oldest, let entry = entries.removeValue(forKey: key) {
            bytes -= entry.bytes
            oldest = entry.newer
            if let oldest { entries[oldest]?.older = nil }
            else { newest = nil }
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        oldest = nil
        newest = nil
        bytes = 0
    }
}
