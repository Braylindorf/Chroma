import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite struct GradientPresetStoreTests {
    private let defaults = TestDefaults.make("preset-recovery")

    private func damaged<T: Encodable>(_ a: T, _ b: T) throws -> Data {
        let encoder = JSONEncoder()
        return Data("[".utf8) + (try encoder.encode(a)) + Data(",null,".utf8) + (try encoder.encode(b)) + Data("]".utf8)
    }

    @Test func savesReadableGradientsAndBacksUpTheOriginalOnce() throws {
        let a = GradientPresetItem(gradient: .blackWhite)
        let b = GradientPresetItem(gradient: .twoColor(.white, .black, name: "Reverse"))
        let data = try damaged(a, b), key = GradientPresetStore.storageKey
        defaults.set(data, forKey: key)
        let store = GradientPresetStore(defaults: defaults)
        #expect(store.presets == [a, b])
        #expect(defaults.data(forKey: key) == data)
        #expect(defaults.object(forKey: key + ".unreadable") == nil)
        let added = store.add(.blackWhite, name: "New")
        store.rename(id: added.id, to: "Third")
        #expect(defaults.array(forKey: key + ".unreadable") as? [Data] == [data])
        #expect(GradientPresetStore(defaults: defaults).presets == store.presets)
    }

    @Test func aNonfiniteStopDoesNotBlockSavingTheNextPreset() {
        let store = GradientPresetStore(defaults: defaults)
        store.add(.twoColor(RGBA(r: .nan, g: 0, b: 0), .white, name: "Bad stop"))
        let next = store.add(.blackWhite, name: "Next")
        let reloaded = GradientPresetStore(defaults: defaults)
        #expect(reloaded.presets.contains(next))
    }

    @Test func damagedPatternsKeepTheOtherPatternsAndSelection() throws {
        let a = Pattern(name: "A", width: 1, height: 1, rgba8: Data([0, 0, 0, 255]))
        let b = Pattern(name: "B", width: 1, height: 1, rgba8: Data([255, 255, 255, 255]))
        let data = try damaged(a, b), key = PatternPresetStore.storageKey
        defaults.set(data, forKey: key)
        defaults.set(b.id.uuidString, forKey: PatternPresetStore.selectedKey)
        let store = PatternPresetStore(defaults: defaults)
        #expect(store.patterns.map(\.id) == [a.id, b.id])
        #expect(store.selectedPatternID == b.id)
        store.rename(id: b.id, to: "White")
        #expect(defaults.array(forKey: key + ".unreadable") as? [Data] == [data])
        #expect(PatternPresetStore(defaults: defaults).patterns == store.patterns)
    }

    @Test func aDeliberatelyEmptyListAndAnUnreadableListStayDistinct() {
        let key = GradientPresetStore.storageKey
        defaults.set(Data("[]".utf8), forKey: key)
        let empty = GradientPresetStore(defaults: defaults)
        #expect(empty.presets.isEmpty)
        empty.add(.blackWhite)
        #expect(defaults.object(forKey: key + ".unreadable") == nil)
        defaults.set("broken", forKey: key)
        let broken = GradientPresetStore(defaults: defaults)
        #expect(broken.presets == GradientPresetStore.defaultItems())
        broken.add(.blackWhite)
        #expect(defaults.stringArray(forKey: key + ".unreadable") == ["broken"])
    }
}
