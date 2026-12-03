import ChromaCore
import Foundation
import Testing
import zlib
@testable import ChromaIO

struct Planar16TIFFTests {
    @Test(arguments: [false, true], Array(0..<4))
    func keepsSeparateAlpha(gray: Bool, layout: Int) throws {
        let littleEndian = layout.isMultiple(of: 2)
        let tiled = layout >= 2
        let size = IntSize(width: 7, height: 5)
        let channels = gray ? 2 : 4
        let block = tiled ? IntSize(width: 16, height: 16) : size
        func pixel(_ x: Int, _ y: Int) -> SIMD4<UInt16> {
            let r = UInt16(4321 + x * 137 + y)
            let a = (x + y).isMultiple(of: 3) ? 0 : UInt16(17 + y * 137 + x)
            return SIMD4(r, gray ? r : 2000 + r, gray ? r : ~r, a)
        }
        var file = Data(littleEndian ? [0x49, 0x49] : [0x4d, 0x4d])
        func append<T: FixedWidthInteger>(_ word: T, to out: inout Data) {
            withUnsafeBytes(of: littleEndian ? word.littleEndian : word.bigEndian) { out.append(contentsOf: $0) }
        }
        func field(_ tag: UInt16, type: UInt16, count: Int = 1, value: Int) {
            append(tag, to: &file)
            append(type, to: &file)
            append(UInt32(count), to: &file)
            if type == 3, count == 1 {
                append(UInt16(value), to: &file)
                append(UInt16(0), to: &file)
            } else {
                append(UInt32(value), to: &file)
            }
        }

        var payloads: [Data] = []
        for i in 0..<channels {
            let component = i == channels - 1 ? 3 : i
            var raw = Data()
            for y in 0..<block.height {
                var left: UInt16 = 0
                for x in 0..<block.width {
                    let value = pixel(x, y)[component]
                    append(value &- left, to: &raw)
                    left = value
                }
            }
            var length = compressBound(uLong(raw.count))
            var encoded = Data(count: Int(length))
            let status = encoded.withUnsafeMutableBytes { target in
                raw.withUnsafeBytes { source in
                    compress(target.bindMemory(to: UInt8.self).baseAddress, &length,
                             source.bindMemory(to: UInt8.self).baseAddress, uLong(raw.count))
                }
            }
            try #require(status == Z_OK)
            payloads.append(Data(encoded.prefix(Int(length))))
        }

        let fieldCount: UInt16 = tiled ? 13 : 12
        let table = 8 + 2 + Int(fieldCount) * 12 + 4
        let bits = table
        let offsets = bits + (gray ? 0 : channels * 2)
        let lengths = offsets + channels * 4
        append(UInt16(42), to: &file)
        append(UInt32(8), to: &file)
        append(fieldCount, to: &file)
        field(256, type: 4, value: size.width)
        field(257, type: 4, value: size.height)
        if gray {
            append(UInt16(258), to: &file)
            append(UInt16(3), to: &file)
            append(UInt32(2), to: &file)
            append(UInt16(16), to: &file)
            append(UInt16(16), to: &file)
        } else {
            field(258, type: 3, count: channels, value: bits)
        }
        field(259, type: 3, value: 8)
        field(262, type: 3, value: gray ? 1 : 2)
        if !tiled { field(273, type: 4, count: channels, value: offsets) }
        field(277, type: 3, value: channels)
        if !tiled {
            field(278, type: 4, value: size.height)
            field(279, type: 4, count: channels, value: lengths)
        }
        field(284, type: 3, value: 2)
        field(317, type: 3, value: 2)
        if tiled {
            field(322, type: 4, value: block.width)
            field(323, type: 4, value: block.height)
            field(324, type: 4, count: channels, value: offsets)
            field(325, type: 4, count: channels, value: lengths)
        }
        field(338, type: 3, value: 2)
        append(UInt32(0), to: &file)
        if !gray {
            for _ in 0..<channels { append(UInt16(16), to: &file) }
        }
        var next = lengths + channels * 4
        for payload in payloads {
            append(UInt32(next), to: &file)
            next += payload.count
        }
        for payload in payloads { append(UInt32(payload.count), to: &file) }
        for payload in payloads { file.append(payload) }

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("planar.tif")
            try file.write(to: url)
            let document = try DocumentIO.read(from: url)
            #expect(document.pixelFormat == .rgba16u)
            let raster = try #require(document.activeLayer?.raster)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    #expect(raster.exact16Pixel(at: IntPoint(x: x, y: y)) == pixel(x, y))
                }
            }
        }
    }
}
