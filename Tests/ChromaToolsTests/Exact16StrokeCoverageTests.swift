import ChromaCore
@testable import ChromaTools
import Darwin
import Synchronization
import Testing

struct Exact16StrokeCoverageTests {
    @Test func evictedTilesKeepFloat32AccumulationAndReuseClearedMemory() throws {
        let store = Exact16StrokeCoverage(capacity: 2)
        let a = TileCoord(x: -1, y: 7), b = TileCoord(x: 0, y: 7)
        let c = TileCoord(x: 1, y: 7), d = TileCoord(x: 2, y: 7)
        let bits: UInt32 = 0x3ED48117
        try store.tile(at: a).values[1] = Float(bitPattern: bits)
        try store.tile(at: b).values[1] = 0.5
        #expect(try store.tile(at: c).values[1] == 0)
        #expect(try store.tile(at: a).values[1].bitPattern == bits)
        #expect(try store.tile(at: b).values[1] == 0.5)
        try store.tile(at: a).values[1] *= 0.75
        #expect(try store.tile(at: d).values[1] == 0)
        #expect(try store.tile(at: b).values[1] == 0.5)
        #expect(try store.tile(at: a).values[1] == Float(bitPattern: bits) * 0.75)
    }

    @Test func mixedPigmentSpillsAlongWithCoverage() throws {
        let store = Exact16StrokeCoverage(capacity: 1, variable: true)
        let a = TileCoord(x: 3, y: -7), b = TileCoord(x: -1, y: 3)
        let pigment = SIMD4<Float>(0.2719311, 0.0833929, 0.4127137, 0.789319)
        try store.tile(at: a).mixed[43] = pigment
        try store.tile(at: a).values[43] = 0.3127237
        #expect(try store.tile(at: b).mixed[43] == .zero)
        #expect(try store.tile(at: b).values[43] == 0)
        #expect(try store.tile(at: a).mixed[43] == pigment)
        #expect(try store.tile(at: a).values[43] == 0.3127237)
    }

    @Test func oversizedPickupSpillsWithoutRoundingOrChangingItsSnapshot() throws {
        let rect = IntRect(x: 2, y: 12, width: 1025, height: 513)
        func value(_ x: Int, _ y: Int) -> SIMD4<Float> {
            SIMD4(Float(x) / 5503, Float(y) / 7211, Float(x - y) / 5023, 0.790211)
        }
        let snapshot = try Exact16SmudgePickup(rect: rect, read: value, shouldContinue: { true })
        for y in stride(from: rect.maxY - 1, through: rect.minY, by: -45) {
            for x in stride(from: rect.minX, to: rect.maxX, by: 65) {
                #expect(snapshot.pixel(x, y) == value(x, y))
            }
        }
        #expect(!snapshot.failed)
    }

    @MainActor @Test(arguments: [false, true])
    func finalizationReattachesNativeStorageAfterTheLastDabRestoresItsWords(_ allocated: Bool) throws {
        let size = IntSize(width: 24, height: 24)
        let point = IntPoint(x: 6, y: 6)
        var raster = RasterContent(format: .rgba16u)
        let words = SIMD4<UInt16>(22339, 38593, 57137, 0)
        if allocated {
            raster.editExact16(in: IntRect(origin: point, size: IntSize(width: 1, height: 1))) { _, _ in words }
        }
        let original = Layer(name: "Native", content: .pixels(raster))
        let ctx = MockToolContext(Document(size: size, pixelFormat: .rgba16u, layers: [original]))
        let destination = try #require(PaintDestination(ctx, allowsExact16: true))
        let usePreview = Mutex(true)
        let effect: DabInk = .replace { _, _, base in
            usePreview.withLock { $0 } ? SIMD4(0.17, 0.29, 0.42, 0.81) : base
        }
        var settings = BrushSettings(diameter: 5, hardness: 1)
        settings.pressureControlsSize = false
        settings.pressureControlsOpacity = true
        let start = BrushSample(paintEvent(6.5, 6.5, pressure: 0.6, tablet: true))
        let end = BrushSample(paintEvent(6.5, 6.5, pressure: 1, tablet: true))
        let stroke = BrushStroke(destination: destination, settings: settings, start: start,
                                 shape: .ellipse, ink: .bounded(.fixed(effect)))
        var edited = original
        try #require(stroke.apply(to: &edited) != nil)
        #expect(edited.raster?.exact16Pixel(at: point) != raster.exact16Pixel(at: point))
        usePreview.withLock { $0 = false }
        stroke.accept(.finish(end, usePreviousPressure: false))
        try #require(stroke.apply(to: &edited) != nil)
        #expect(edited.raster?.exact16Pixel(at: point) == raster.exact16Pixel(at: point))
        let coord = TileCoord(x: 0, y: 0)
        var repaired: [TileCoord] = []
        stroke.finalizeExactPreview(in: &edited) { coord, _ in repaired.append(coord) }
        #expect(repaired == [coord])
        #expect(stroke.exactDidChange == false)
        #expect(edited.raster?.surface.tiles[coord]?.version == raster.surface.tiles[coord]?.version)
        #expect(edited.raster?.surface.tiles[coord]?.storage === raster.surface.tiles[coord]?.storage)
    }

    @MainActor @Test func parallelFinishPreservesLivePickupAcrossTiles() throws {
        let size = IntSize(width: 600, height: 520)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in
            SIMD4(UInt16(point.x * 91), UInt16(point.y * 99), 49159, 51233)
        }
        let original = Layer(name: "Native", content: .pixels(raster))
        let ctx = MockToolContext(Document(size: size, pixelFormat: .rgba16u, layers: [original]))
        let destination = try #require(PaintDestination(ctx, allowsExact16: true))
        var settings = BrushSettings(diameter: 200, hardness: 0.3, spacing: 0.22)
        settings.flow = 0.5
        settings.smoothing = 0

        func paint(finishing: Bool) throws -> RasterContent {
            let start = BrushSample(paintEvent(214, 251))
            let end = BrushSample(paintEvent(329, 267))
            let smudge = SmudgeInk(strength: 0.6, fingerColor: nil, merged: nil, initial: destination.original)
            let stroke = BrushStroke(destination: destination, settings: settings, start: start,
                                     shape: .ellipse, ink: .bounded(.smudge(smudge)))
            var layer = original
            _ = stroke.apply(to: &layer, finishing: finishing)
            stroke.accept(.finish(end, usePreviousPressure: false))
            var changed: Set<TileCoord> = []
            try #require(stroke.apply(to: &layer, finishing: finishing, changedTile: { changed.insert($0) }) != nil)
            #expect(changed.count > 1)
            stroke.finalizeExactPreview(in: &layer) { _, _ in }
            #expect(stroke.exactDidChange == true)
            return try #require(layer.raster)
        }

        let serial = try paint(finishing: false)
        let parallel = try paint(finishing: true)
        #expect(Set(serial.surface.tiles.keys) == Set(parallel.surface.tiles.keys))
        for (coord, tile) in serial.surface.tiles {
            let other = try #require(parallel.surface.tiles[coord])
            #expect(memcmp(tile.storage.baseAddress, other.storage.baseAddress, tile.storage.byteCount) == 0)
        }
        let untouched = TileCoord(x: 2, y: 1)
        #expect(parallel.surface.tiles[untouched]?.storage === raster.surface.tiles[untouched]?.storage)
    }
}
