import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    @Test func cachedPatternChannelsMatchStreamedSamples() throws {
        let tile = Pattern(name: "Dots", width: 2, height: 2, rgba8: Data([
            30, 241, 199, 135, 12, 34, 56, 0, 250, 30, 5, 255, 205, 20, 112, 7
        ]))
        let bounds = IntRect(x: -3, y: 9, width: 31, height: 35)
        let document = Document(size: bounds.size, layers: [])
        let layout = try PSDColorLayout(document: document, options: .init())
        for angle in [0.0, 37.0] {
            let sampler = PatternFill(pattern: tile, scale: 1.5, angle: angle, offset: SIMD2(7, 11)).sampler()
            let cached = try #require(PSDPixelRows.patternRows(sampler, bounds: bounds, layout: layout))
            for channel in [3, 0, 1, 2] {
                for row in 0..<bounds.height {
                    var actual = Data(count: bounds.width), expected = Data(count: bounds.width)
                    actual.withUnsafeMutableBytes { cached(channel, row, $0) }
                    expected.withUnsafeMutableBytes { bytes in
                        layout.row(width: bounds.width, component: channel, matte: false, opaque: false, into: bytes) {
                            sampler.pixel(at: IntPoint(x: bounds.x + $0, y: bounds.y + row))
                        }
                    }
                    #expect(actual == expected)
                }
            }
            let large = IntRect(x: 0, y: 0, width: 1025, height: 1024)
            #expect(PSDPixelRows.patternRows(sampler, bounds: large, layout: layout) == nil)
        }
    }

    /// One raw, positioned pixel layer. Keep the composite independent of the layer samples.
    func layerFile(depth: Int, mode: Int, channels: [(Int16, Data)], mask: Data = Data()) throws -> Data {
        let width = channels[0].1.count * 8 / depth
        var fields = Data()
        try PSDStructure.appendRect(IntRect(x: -2, y: 0, width: width, height: 1), to: &fields)
        fields.appendBE(UInt16(channels.count))
        for (id, bytes) in channels {
            fields.appendBE(id)
            fields.appendBE(UInt32(2 + bytes.count))
        }
        fields.appendTag("8BIMnorm")
        fields.append(contentsOf: [255, 0, 0, 0])
        var extra = Data()
        try extra.appendSized(mask)
        extra.append(Data(count: 8))
        try fields.appendSized(extra)
        var info = Data()
        info.appendBE(Int16(1))
        info.append(fields)
        for (_, bytes) in channels {
            info.appendBE(UInt16(0))
            info.append(bytes)
        }
        var section = Data()
        try section.appendSized(info)
        section.appendBE(UInt32(0))
        return try file(depth: depth, mode: mode, planes: Array(repeating: Data(count: depth / 8), count: mode),
                        section: section)
    }

    @Test(arguments: [1, 3], [false, true])
    func transparentEdgesAndSparseBorders(mode: Int, hidden: Bool) throws {
        let width = 3 * Tile.size
        let red = Data([0, 111, 21, 84, 92, 31]) + Data(count: width - 6)
        let alpha = Data([0, 0, hidden ? 0 : 255, 0, hidden ? 0 : 255, 0]) + Data(count: width - 6)
        var channels: [(Int16, Data)] = [(-1, alpha), (0, red)]
        if mode == 3 {
            channels += [(1, Data([0, 77, 0, 126, 170, 199]) + Data(count: width - 6)),
                         (2, Data([0, 11, 27, 45, 97, 66]) + Data(count: width - 6))]
        }
        let opened = try read(layerFile(depth: 8, mode: mode, channels: channels))
        #expect(opened.canSaveInPlace)
        func verify(_ document: Document, border: Bool) throws {
            let raster = try #require(document.activeLayer?.raster)
            #expect(raster.surface.tiles.count == 1)
            if border {
                #expect(raster.offset.x == -2)
                #expect(PSDPixelRows.bounds(raster) == IntRect(x: -2, y: 0, width: width, height: 1))
            }
            for x in 0...5 {
                let sample = LabFileSamples.straightPixel(raster, x: x - 2, y: 0)
                for (id, bytes) in channels {
                    let actual = sample.simd[id == -1 ? 3 : Int(id)]
                    #expect(Int((actual * 255).rounded()) == Int(bytes[x]))
                }
            }
        }
        try verify(opened.document, border: true)
        for ext in ["psd", "psb"] {
            try verify(read(save(opened.document, ext: ext)).document, border: true)
        }
        let native = try NativeDamageTests().reading(from: opened.document) { _ in }
        let stored = try #require(native.activeLayer?.raster)
        #expect(PSDPixelRows.bounds(stored) == IntRect(x: -1, y: 0, width: 5, height: 1))
        try verify(read(save(native)).document, border: false)
    }
}
