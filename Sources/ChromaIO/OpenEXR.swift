import ChromaCore
import Foundation
import ImageIO

/// Single-part scanline OpenEXR. ImageIO supplies the decoded sample planes; the file
/// header supplies their interpretation and bounds the work before the decoder runs.
enum OpenEXR {
    static let magic = Data([0x76, 0x2f, 0x31, 0x01])

    private struct Header {
        let size: IntSize
        /// The picture's frame, and where the stored pixels start in it.
        let canvas: IntSize
        let offset: IntPoint
        let chromaticities: HDRChromaticities?
        let hasFullSamples: Bool

        init(_ data: Data) throws {
            var input = ByteReader(data)
            guard try input.bytes(4) == magic else { throw IOError.corrupt("invalid OpenEXR signature") }
            let version = try input.little(UInt32.self)
            guard (1...2).contains(version & 0xff), version & ~0x4ff == 0 else {
                throw IOError.unsupportedFormat("this OpenEXR layout (expected a single scanline image)")
            }
            let nameLimit = version & 0x400 == 0 ? 31 : 255
            let expectedTypes = ["dataWindow": "box2i", "displayWindow": "box2i", "channels": "chlist",
                                 "compression": "compression", "chromaticities": "chromaticities"]
            var attributes: [String: ByteReader] = [:]
            while true {
                let name = try input.cString(limit: nameLimit)
                if name.isEmpty { break }
                let type = try input.cString(limit: nameLimit)
                let count = Int(try input.little(UInt32.self))
                guard input.offset - data.startIndex <= 1 << 20, count <= 1 << 20,
                      attributes[name] == nil else { throw IOError.corrupt("invalid OpenEXR header") }
                if let expected = expectedTypes[name], type != expected {
                    throw IOError.corrupt("invalid OpenEXR \(name) attribute")
                }
                attributes[name] = try input.section(count)
            }

            guard var window = attributes["dataWindow"], var display = attributes["displayWindow"],
                  var compression = attributes["compression"], compression.remaining == 1,
                  var channels = attributes["channels"] else { throw IOError.corrupt("incomplete OpenEXR header") }
            let pixels = try Self.window(&window), frame = try Self.window(&display)
            size = pixels.size
            canvas = frame.size
            offset = IntPoint(x: pixels.x - frame.x, y: pixels.y - frame.y)

            if var xy = attributes["chromaticities"] {
                guard xy.remaining == 32 else { throw IOError.corrupt("invalid OpenEXR chromaticities") }
                chromaticities = try HDRChromaticities((0..<8).map { _ in Double(Float(bitPattern: try xy.little(UInt32.self))) })
            } else {
                chromaticities = nil
            }

            var full = false
            var names: Set<String> = []
            var sampleStride = 0
            var subsampled = false
            while true {
                let name = try channels.cString(limit: nameLimit)
                if name.isEmpty { break }
                let pixelType = try channels.little(UInt32.self)
                try channels.skip(4)
                let x = try channels.little(Int32.self), y = try channels.little(Int32.self)
                guard names.insert(name).inserted, names.count <= 256, pixelType <= 2, x > 0, y > 0 else {
                    throw IOError.corrupt("invalid OpenEXR channel list")
                }
                full = full || pixelType == 2
                sampleStride += pixelType == 1 ? 2 : 4
                subsampled = subsampled || x != 1 || y != 1
            }
            guard !names.isEmpty, channels.remaining == 0 else { throw IOError.corrupt("invalid OpenEXR channel list") }
            hasFullSamples = full
            _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: sampleStride)
            let encoding = Int(try compression.u8())
            let rowsPerChunk = [1, 1, 1, 16, 32, 16, 32, 32, 32, 256, 256, 32]
            guard rowsPerChunk.indices.contains(encoding) else { throw IOError.unsupportedFormat("this OpenEXR compression") }
            let rows = rowsPerChunk[encoding]
            let chunks = (size.height + rows - 1) / rows
            var table = try input.section(8 * chunks)
            let firstChunkOffset = input.offset - data.startIndex
            for index in 0..<chunks {
                let offset = try table.little(UInt64.self)
                guard offset >= firstChunkOffset, offset <= data.count - 8 else {
                    throw IOError.corrupt("invalid OpenEXR scanline offset")
                }
                var chunk = ByteReader(data)
                try chunk.skip(Int(offset))
                let start = index * rows
                let y = try chunk.little(Int32.self)
                let length = Int(try chunk.little(UInt32.self))
                let maximumBytes = min(rows, size.height - start) * size.width * sampleStride
                guard y == pixels.y + start, length > 0, length <= chunk.remaining, length <= maximumBytes,
                      encoding != 0 || subsampled || length == maximumBytes else {
                    throw IOError.corrupt("invalid or truncated OpenEXR scanline")
                }
            }
        }

        private static func window(_ input: inout ByteReader) throws -> IntRect {
            guard input.remaining == 16 else { throw IOError.corrupt("invalid OpenEXR image window") }
            let x = Int(try input.little(Int32.self)), y = Int(try input.little(Int32.self))
            let right = Int(try input.little(Int32.self)), bottom = Int(try input.little(Int32.self))
            let size = IntSize(width: right - x + 1, height: bottom - y + 1)
            try HDRRaster.checkSize(size)
            return IntRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    static func read(_ data: Data) throws -> Document {
        let header = try Header(data)
        let profile = try (header.chromaticities ?? .exr).profile(name: "OpenEXR Linear RGB",
                                                                 origin: header.chromaticities == nil ? .assumed : .embedded)
        let options = [kCGImageSourceShouldAllowFloat: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              image.width == header.size.width, image.height == header.size.height,
              image.bitsPerComponent >= 16, image.bitmapInfo.contains(.floatComponents),
              let surface = try ImageTiles.decodedSamples(image, size: header.size, orientation: 1, format: .rgba32f,
                                                          preserveClipboardPrecision: !header.hasFullSamples,
                                                          associatedProviderSamples: true),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw IOError.corrupt("could not decode the OpenEXR pixels at their original precision")
        }
        return HDRRaster.document(size: header.canvas, profile: profile, surface: surface, at: header.offset)
    }

    static func write(_ bands: any CompositeBandSource, light: LinearExport, half: Bool, to file: FileHandle) throws {
        let size = bands.size
        var header = magic
        header.appendLE(UInt32(2))
        func attribute(_ name: String, type: String, _ payload: Data) {
            header.appendCString(name)
            header.appendCString(type)
            header.appendLE(UInt32(payload.count))
            header.append(payload)
        }
        let pixelType: UInt32 = half ? 1 : 2
        var channels = Data()
        for name in ["A", "B", "G", "R"] {
            channels.appendCString(name)
            channels.appendLE(pixelType)
            channels.appendLE(UInt32(0))
            channels.appendLE(UInt32(1))
            channels.appendLE(UInt32(1))
        }
        channels.append(0)
        attribute("channels", type: "chlist", channels)
        attribute("compression", type: "compression", Data([0]))
        var bounds = Data()
        for n in [0, 0, size.width - 1, size.height - 1] { bounds.appendLE(Int32(n)) }
        attribute("dataWindow", type: "box2i", bounds)
        attribute("displayWindow", type: "box2i", bounds)
        attribute("lineOrder", type: "lineOrder", Data([0]))
        var one = Data()
        one.appendLE(Float(1).bitPattern)
        attribute("pixelAspectRatio", type: "float", one)
        attribute("screenWindowCenter", type: "v2f", Data(count: 8))
        attribute("screenWindowWidth", type: "float", one)
        var xy = Data()
        for value in light.chromaticities.values { xy.appendLE(Float(value).bitPattern) }
        attribute("chromaticities", type: "chromaticities", xy)
        header.append(0)

        let sampleBytes = half ? 2 : 4
        let rowBytes = size.width * sampleBytes * 4
        let firstRow = header.count + 8 * size.height
        for y in 0..<size.height { header.appendLE(UInt64(firstRow + y * (8 + rowBytes))) }
        try file.write(contentsOf: header)

        var row = Data(count: rowBytes + 8)
        try HDRRaster.forEachRow(bands) { band, y in
            try row.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                output.storeBytes(of: Int32(y).littleEndian, as: Int32.self)
                output.storeBytes(of: Int32(rowBytes).littleEndian, toByteOffset: 4, as: Int32.self)
                for x in 0..<size.width {
                    let pixel = try light.pixel(band.pixel(x: x, y: y))
                    for channel in 0..<4 {
                        let offset = 8 + (channel * size.width + x) * sampleBytes
                        let value = pixel[3 - channel]
                        if half {
                            output.storeBytes(of: Float16(value).bitPattern.littleEndian, toByteOffset: offset, as: UInt16.self)
                        } else {
                            output.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: offset, as: UInt32.self)
                        }
                    }
                }
            }
            try file.write(contentsOf: row)
        }
    }
}

private extension ByteReader {
    mutating func little<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        try number(type).byteSwapped
    }

    mutating func cString(limit: Int) throws -> String {
        let start = offset
        while offset - start <= limit {
            if try u8() == 0 { return String(decoding: data[start..<(offset - 1)], as: UTF8.self) }
        }
        throw IOError.corrupt("invalid OpenEXR header name")
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendCString(_ value: String) {
        append(contentsOf: value.utf8)
        append(0)
    }
}
