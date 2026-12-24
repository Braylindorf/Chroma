import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

/// The writer and the reader hold a layer to the same size, so a saved file always opens again.
@Suite struct PSDRasterLimitTests {
    @Test func excessiveGroupDepthCannotReplaceAReadablePSD() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("groups.psd")
            let size = IntSize(width: 1, height: 1)
            let image = PixelBuffer(width: 1, height: 1, fill: .white)
            var layer = Layer.pixels("Content", buffer: image)
            for _ in 0..<255 { layer = .group("Group", children: [layer]) }
            try DocumentIO.writePSD(Document(size: size, layers: [layer]), flattened: image, to: url)
            let original = try Data(contentsOf: url)
            let restored = try DocumentIO.read(from: url)
            #expect(restored.layerTree.map(\.depth) == Array(0...255))
            #expect(restored.allLayers.last?.name == "Content")
            let deeper = Document(size: size, layers: [.group("Outer", children: [layer])])
            #expect(throws: IOError.self) { try DocumentIO.writePSD(deeper, flattened: image, to: url) }
            #expect(try Data(contentsOf: url) == original)
            _ = try DocumentIO.read(from: url)
        }
    }

    /// A layer that covers `size` with two painted pixels, one in each far corner.
    private func document(layer size: IntSize, depth: BitDepth) -> Document {
        let format = ColorMode.rgb.pixelFormat(for: depth)
        var raster = RasterContent(format: format)
        for p in [IntPoint.zero, IntPoint(x: size.width - 1, y: size.height - 1)] {
            raster.surface.fill(premultiplied: SIMD4(0.5, 0.25, 1, 1), in: IntRect(origin: p, size: IntSize(width: 1, height: 1)))
        }
        return Document(size: IntSize(width: 8, height: 8), pixelFormat: format,
                        layers: [Layer(name: "Wide", content: .pixels(raster))])
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func theWriterAndReaderAcceptTheSameLayers(depth: BitDepth) throws {
        // The widest layer a lowered limit admits, then one column more.
        let limit = 64 * 64 * 8, height = 64
        let widest = limit / height / min(ColorMode.rgb.pixelFormat(for: depth).bytesPerPixel, 8)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("limit.psd")
            func write(width: Int, limit: Int) throws {
                let document = document(layer: IntSize(width: width, height: height), depth: depth)
                try PSDStructure.$maximumRasterBytes.withValue(limit) {
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                }
            }
            func read() throws -> Document {
                try PSDStructure.$maximumRasterBytes.withValue(limit) { try PSDReader.read(Data(contentsOf: url)) }
            }
            try write(width: widest, limit: limit)
            let raster = try #require(try read().layers.first?.raster)
            #expect(PSDPixelRows.bounds(raster) == IntRect(size: IntSize(width: widest, height: height)))
            expectPixel(raster.pixel(atDocument: IntPoint(x: widest - 1, y: height - 1)), SIMD4(0.5, 0.25, 1, 1))

            #expect(throws: IOError.self) { try write(width: widest + 1, limit: limit) }
            try write(width: widest + 1, limit: .max)
            #expect(throws: IOError.self) { try read() }
        }
    }

    /// Masks take one coverage sample per pixel, so the limit is the same at every depth.
    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func theWriterAndReaderAcceptTheSameMasks(depth: BitDepth) throws {
        let height = 64, widest = 512, limit = height * widest
        func masked(width: Int) -> Document {
            var document = document(layer: IntSize(width: 2, height: 2), depth: depth)
            var mask = LayerMask(size: IntSize(width: width, height: height))
            mask.buffer.data[1] = 64
            mask.buffer.data[width * height - 1] = 0
            document.layers[0].mask = mask
            document.bitDepth = depth
            return document
        }
        let original = masked(width: widest)
        let reopened = try #require(try reopen(original, limit: limit).layers.first?.mask)
        #expect(reopened.size == IntSize(width: widest, height: height))
        for x in [0, 1, widest - 1] {
            #expect(reopened.coverage(atDocument: IntPoint(x: x, y: 0)) == original.layers[0].mask?.coverage(atDocument: IntPoint(x: x, y: 0)), "\(x)")
        }
        #expect(reopened.coverage(atDocument: IntPoint(x: widest - 1, y: height - 1)) == 0)
        try expectBothRefuse(masked(width: widest + 1), limit: limit)
    }

    @Test(arguments: [BitDepth.sixteen, .thirtyTwo])
    func masksDecodeInSubtileBandsAndRefuseOversizedRowsBeforeReplacingTheFile(depth: BitDepth) throws {
        let width = 128
        let rowBytes = width * depth.rawValue / 8
        func masked(width: Int) -> Document {
            var original = document(layer: IntSize(width: 2, height: 2), depth: depth)
            var mask = LayerMask(size: IntSize(width: width, height: 13), fill: 128)
            mask.buffer.data[0] = 37
            mask.buffer.data[width * 13 - 1] = 241
            original.layers[0].mask = mask
            original.bitDepth = depth
            return original
        }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("mask.psd")
            func save(_ document: Document) throws {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            }
            let original = masked(width: width)
            let wider = masked(width: width + 1)
            try PSDStructure.$maximumMaskBandBytes.withValue(rowBytes) {
                try save(original)
                let saved = try Data(contentsOf: url)
                #expect(throws: IOError.self) { try save(wider) }
                #expect(try Data(contentsOf: url) == saved)
                let restored = try #require(DocumentIO.read(from: url).layers.first?.mask)
                let expected = try #require(original.layers[0].mask)
                #expect(restored.size == expected.size)
                if depth == .sixteen {
                    #expect(restored.wordBuffer?.data == expected.buffer.data.map { UInt16($0) * 257 })
                } else {
                    #expect(restored.buffer.data == expected.buffer.data)
                }
            }
            try save(wider)
            try PSDStructure.$maximumMaskBandBytes.withValue(rowBytes) {
                do {
                    _ = try DocumentIO.read(from: url)
                    Issue.record("An oversized mask row passed the reader's budget")
                } catch IOError.tooLarge {}
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func edgeTilesCountTowardTheLayerLimit(tall: Bool, sparse: Bool) throws {
        func layer(length: Int) -> Document {
            let size = tall ? IntSize(width: 5, height: length) : IntSize(width: length, height: 5)
            var original = document(layer: size, depth: .thirtyTwo)
            if !sparse {
                var raster = RasterContent(format: .rgba32f)
                raster.surface.fill(premultiplied: SIMD4(repeating: 1), in: IntRect(size: size))
                original.layers[0].content = .pixels(raster)
            }
            return original
        }
        let budget = 3 * Tile.size * Tile.size * PixelBuffer.bytesPerPixel
        let fits = layer(length: 3 * Tile.size), oversized = layer(length: 3 * Tile.size + 1)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("padded.psd")
            func save(_ document: Document) throws {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            }
            try RasterIO.$maximumRasterBytes.withValue(budget) {
                try save(fits)
                let saved = try Data(contentsOf: url)
                #expect(throws: IOError.self) { try save(oversized) }
                #expect(try Data(contentsOf: url) == saved)
                let restored = try #require(DocumentIO.read(from: url).layers.first?.raster)
                #expect(restored.surface.tiles.count == (sparse ? 2 : 3))
            }
            try save(oversized)
            RasterIO.$maximumRasterBytes.withValue(budget) {
                #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
            }
        }
    }

    @Test func extremeLayerBoundsAreRefusedWithoutAllocatingTiles() {
        #expect(throws: IOError.self) {
            try PSDStructure.checkLayerRaster(IntSize(width: 16_777_216, height: 5), format: .rgba32f)
        }
    }

    /// Without layer records the document reopens from the merged image.
    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func aDocumentWithoutLayersReopens(depth: BitDepth) throws {
        let format = ColorMode.rgb.pixelFormat(for: depth)
        let height = 64, widest = 128, limit = height * widest * min(format.bytesPerPixel, 8)
        func blank(width: Int) -> Document {
            var document = Document(size: IntSize(width: width, height: height), pixelFormat: format, layers: [])
            document.layers = [] // An empty list starts with a Background layer.
            document.bitDepth = depth
            return document
        }
        let reopened = try reopen(blank(width: widest), limit: limit)
        #expect(reopened.size == IntSize(width: widest, height: height))
        #expect(reopened.layers.isEmpty)
        try expectWriterRefuses(blank(width: widest + 1), limit: limit)
    }

    @Test func aBitmapReopens() throws {
        let height = 64, widest = 128, limit = height * widest * 4
        func bitmap(width: Int) -> Document {
            var document = Document(size: IntSize(width: width, height: height), layers: [.pixels("Background")])
            document.colorMode = .bitmap
            document.bitDepth = .one
            return document
        }
        #expect(try reopen(bitmap(width: widest), limit: limit).colorMode == .bitmap)
        try expectBothRefuse(bitmap(width: widest + 8), limit: limit)
    }

    private func reopen(_ document: Document, writing: Int? = nil, limit: Int) throws -> Document {
        var reopened: Document?
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("limit.psd")
            try PSDStructure.$maximumRasterBytes.withValue(writing ?? limit) {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            }
            reopened = try PSDStructure.$maximumRasterBytes.withValue(limit) { try PSDReader.read(Data(contentsOf: url)) }
        }
        return try #require(reopened)
    }

    private func expectWriterRefuses(_ document: Document, limit: Int) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("limit.psd")
            #expect(throws: IOError.self) {
                try PSDStructure.$maximumRasterBytes.withValue(limit) {
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    private func expectBothRefuse(_ document: Document, limit: Int) throws {
        try expectWriterRefuses(document, limit: limit)
        #expect(throws: IOError.self) { try reopen(document, writing: .max, limit: limit) }
    }

    @Test func thirtyTwoBitLayersMayCoverAsManyPixelsAsSixteenBitOnes() throws {
        let largest = IntSize(width: 16384, height: 8192)
        for format in [PixelFormat.rgba16u, .rgba16f, .rgba32f] {
            try PSDStructure.checkLayerRaster(largest, format: format)
            #expect(throws: IOError.self) {
                try PSDStructure.checkLayerRaster(IntSize(width: largest.width + 1, height: largest.height), format: format)
            }
        }
    }
}
