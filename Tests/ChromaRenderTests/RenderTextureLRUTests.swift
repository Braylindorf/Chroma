import Testing
@testable import ChromaRender

struct RenderTextureLRUTests {
    @Test func aHitPromotesOneTileAndTrimWaitsForSubmission() {
        var cache = RenderTextureLRU<Int, String>(budget: 3)
        for i in 0..<4 { cache.store("tile \(i)", for: i, bytes: 1) }
        // A pass can still bind the oldest tile before it submits.
        #expect(cache.value(for: 0) == "tile 0")
        #expect(cache.value(for: 2) == "tile 2")
        #expect(cache.value(for: 2) == "tile 2")
        cache.trim()
        #expect(cache.value(for: 1) == nil)
        cache.store("next", for: 4, bytes: 1)
        cache.trim()
        #expect(cache.value(for: 3) == nil)
        #expect(cache.value(for: 0) == "tile 0")
        #expect(cache.value(for: 2) == "tile 2")
        #expect(cache.value(for: 4) == "next")
    }

    @Test func replacementUpdatesCostAndBulkEvictionKeepsTheNewest() {
        var cache = RenderTextureLRU<Int, Int>(budget: 8)
        for i in 0..<4 { cache.store(i, for: i, bytes: 2) }
        cache.store(11, for: 1, bytes: 3)
        cache.store(12, for: 1, bytes: 5)
        cache.store(13, for: 1, bytes: 9)
        cache.trim()
        #expect(cache.value(for: 0) == nil)
        #expect(cache.value(for: 2) == nil)
        #expect(cache.value(for: 3) == 3)
        #expect(cache.value(for: 1) == 12)
        cache.store(14, for: 1, bytes: 1)
        cache.store(15, for: 5, bytes: 5)
        cache.trim()
        #expect(cache.value(for: 3) == 3)
        #expect(cache.value(for: 1) == 14)
        #expect(cache.value(for: 5) == 15)
    }

    @Test func copiesAndPurgesHaveIndependentEvictionOrder() {
        var first = RenderTextureLRU<Int, Int>(budget: 2)
        first.store(0, for: 0, bytes: 1)
        first.store(1, for: 1, bytes: 1)
        var second = first
        _ = first.value(for: 0)
        first.store(2, for: 2, bytes: 1)
        second.store(2, for: 2, bytes: 1)
        first.trim()
        second.trim()
        #expect(first.value(for: 1) == nil)
        #expect(second.value(for: 0) == nil)
        first.removeAll()
        first.store(3, for: 2, bytes: 2)
        first.trim()
        #expect(first.value(for: 0) == nil)
        #expect(first.value(for: 2) == 3)
        #expect(second.value(for: 2) == 2)
    }
}
