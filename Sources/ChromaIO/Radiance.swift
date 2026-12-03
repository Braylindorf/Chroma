import ChromaCore
import Darwin
import Foundation

/// Radiance RGBE scanlines, including the flat and legacy repeat encodings.
enum Radiance {
    private static let rleWidth = 8...32767

    private struct Header {
        let size: IntSize
        let chromaticities: HDRChromaticities?
        let gain: SIMD3<Double>
        let major: Substring
        let minor: Substring

        var rowMajor: Bool { major.last == "Y" }
        var scanlines: Int { rowMajor ? size.height : size.width }
        var samples: Int { rowMajor ? size.width : size.height }

        init(_ input: inout ByteReader) throws {
            let signature = try Self.line(&input)
            guard signature == "#?RADIANCE" || signature == "#?RGBE" else {
                throw IOError.corrupt("invalid Radiance signature")
            }
            var encoding: Substring?
            var xy: HDRChromaticities?
            var gain = SIMD3<Double>(repeating: 1)
            while true {
                let line = try Self.line(&input)
                if line.isEmpty { break }
                guard input.offset - input.data.startIndex <= 1 << 20 else {
                    throw IOError.corrupt("Radiance header is too large")
                }
                let field = line.split(separator: "=", maxSplits: 1)
                guard field.count == 2 else { continue }
                switch field[0] {
                case "FORMAT":
                    guard encoding == nil else { throw IOError.corrupt("duplicate Radiance format") }
                    encoding = field[1]
                case "PRIMARIES": xy = try HDRChromaticities(Self.numbers(field[1]))
                case "EXPOSURE":
                    let value = try Self.numbers(field[1])
                    guard value.count == 1 else { throw IOError.corrupt("invalid Radiance exposure") }
                    gain *= value[0]
                case "COLORCORR":
                    let value = try Self.numbers(field[1])
                    guard value.count == 3 else { throw IOError.corrupt("invalid Radiance color correction") }
                    gain *= SIMD3(value[0], value[1], value[2])
                default: break
                }
                guard (0..<3).allSatisfy({ gain[$0].isFinite && gain[$0] > 0 }) else {
                    throw IOError.corrupt("invalid Radiance exposure or color correction")
                }
            }
            guard let encoding else { throw IOError.corrupt("missing Radiance format") }
            guard encoding == "32-bit_rle_rgbe" else { throw IOError.unsupportedFormat("Radiance \(encoding)") }
            let resolution = try Self.line(&input).split(whereSeparator: \.isWhitespace)
            let axes: Set<Substring> = ["+X", "-X", "+Y", "-Y"]
            guard resolution.count == 4, axes.contains(resolution[0]), axes.contains(resolution[2]),
                  resolution[0].last != resolution[2].last,
                  let outer = Int(resolution[1]), let inner = Int(resolution[3]) else {
                throw IOError.corrupt("invalid Radiance resolution line")
            }
            major = resolution[0]
            minor = resolution[2]
            size = major.last == "Y" ? IntSize(width: inner, height: outer) : IntSize(width: outer, height: inner)
            try HDRRaster.checkSize(size)
            chromaticities = xy
            self.gain = gain
        }

        private static func line(_ input: inout ByteReader) throws -> String {
            let start = input.offset
            while input.offset - start <= 8192 {
                if try input.u8() == 10 {
                    let end = input.offset - 1
                    let text = input.data[start..<end]
                    return String(decoding: text.last == 13 ? text.dropLast() : text, as: UTF8.self)
                }
            }
            throw IOError.corrupt("Radiance header line is too long")
        }

        private static func numbers(_ line: Substring) throws -> [Double] {
            try line.split(whereSeparator: \.isWhitespace).map {
                guard let value = Double($0), value.isFinite else {
                    throw IOError.corrupt("invalid Radiance header number")
                }
                return value
            }
        }

        private func increasing(_ axis: Substring) -> Bool { axis == "+X" || axis == "-Y" }
        var majorIncreasing: Bool { increasing(major) }
        var minorIncreasing: Bool { increasing(minor) }
    }

    static func read(_ data: Data) throws -> Document {
        var input = ByteReader(data)
        let header = try Header(&input)
        let profile = try (header.chromaticities ?? .radiance).profile(name: "Radiance Linear RGB",
                                                                      origin: header.chromaticities == nil ? .assumed : .embedded)
        let samples = header.samples
        let rowsPerBand = max(1, min(Tile.size, (4 << 20) / (samples * 16)))
        var scanline = [SIMD4<UInt8>](repeating: .zero, count: samples)
        var raster = RasterContent(format: .rgba32f)
        for start in stride(from: 0, to: header.scanlines, by: rowsPerBand) {
            try Task.checkCancellation()
            let count = min(rowsPerBand, header.scanlines - start)
            let origin = header.majorIncreasing ? start : header.scanlines - start - count
            let rect = header.rowMajor ? IntRect(x: 0, y: origin, width: samples, height: count)
                                        : IntRect(x: origin, y: 0, width: count, height: samples)
            let pixels = try [SIMD4<Float>](unsafeUninitializedCapacity: count * samples) { band, initialized in
                for row in 0..<count {
                    try readScanline(&input, into: &scanline)
                    let i = header.majorIncreasing ? row : count - 1 - row
                    for x in 0..<samples {
                        let j = header.minorIncreasing ? x : samples - 1 - x
                        let index = header.rowMajor ? i * samples + j : j * count + i
                        let p = scanline[x]
                        var color = SIMD3<Double>.zero
                        if p.w != 0 {
                            let scale = scalbn(1.0, Int32(p.w) - 136)
                            color = (SIMD3(Double(p.x), Double(p.y), Double(p.z)) + 0.5) * scale / header.gain
                            guard (0..<3).allSatisfy({ Float(color[$0]).isFinite }) else {
                                throw IOError.corrupt("Radiance exposure exceeds Float32 range")
                            }
                        }
                        band.initializeElement(at: index, to: SIMD4(Float(color.x), Float(color.y), Float(color.z), 1))
                    }
                }
                initialized = band.count
            }
            pixels.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: rect.width, in: rect) }
        }
        return HDRRaster.document(size: header.size, profile: profile, surface: raster.surface)
    }

    private static func readScanline(_ input: inout ByteReader, into row: inout [SIMD4<UInt8>]) throws {
        func pixel(_ input: inout ByteReader) throws -> SIMD4<UInt8> {
            try SIMD4(input.u8(), input.u8(), input.u8(), input.u8())
        }

        let first = try pixel(&input)
        if rleWidth.contains(row.count), first.x == 2, first.y == 2, first.z < 128 {
            guard Int(first.z) * 256 + Int(first.w) == row.count else {
                throw IOError.corrupt("incorrect Radiance scanline width")
            }
            for channel in 0..<4 {
                var x = 0
                while x < row.count {
                    let packet = Int(try input.u8())
                    let length = packet > 128 ? packet - 128 : packet
                    guard length > 0, length <= row.count - x else {
                        throw IOError.corrupt("invalid Radiance scanline packet")
                    }
                    if packet > 128 {
                        let value = try input.u8()
                        for i in x..<(x + length) { row[i][channel] = value }
                    } else {
                        let values = try input.bytes(length)
                        for (i, value) in values.enumerated() { row[x + i][channel] = value }
                    }
                    x += length
                }
            }
            return
        }

        var sample = first
        var previous = SIMD4<UInt8>.zero
        var x = 0
        var shift = 0
        while true {
            if sample.x == 1, sample.y == 1, sample.z == 1 {
                // Consecutive repeat packets store the count in base 256, least significant byte first.
                guard x > 0, shift <= 16 else { throw IOError.corrupt("invalid Radiance repeat packet") }
                let length = Int(sample.w) << shift
                guard length <= row.count - x else { throw IOError.corrupt("Radiance repeat exceeds the scanline") }
                for i in x..<(x + length) { row[i] = previous }
                x += length
                shift += 8
            } else {
                row[x] = sample
                previous = sample
                x += 1
                shift = 0
            }
            if x == row.count { return }
            sample = try pixel(&input)
        }
    }

    static func write(_ bands: any CompositeBandSource, light: LinearExport, to file: FileHandle) throws {
        let width = bands.size.width
        let xy = light.chromaticities.values.map { String(Float($0)) }.joined(separator: " ")
        let header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\nPRIMARIES=\(xy)\n\n-Y \(bands.size.height) +X \(width)\n"
        try file.write(contentsOf: Data(header.utf8))
        let compressed = rleWidth.contains(width)
        var samples = [SIMD4<UInt8>](repeating: .zero, count: width)
        var output = Data()
        output.reserveCapacity(width * 5 + 4)
        try HDRRaster.forEachRow(bands) { band, y in
            for x in 0..<width {
                let p = try light.pixel(band.pixel(x: x, y: y))
                let white = 1 - RasterIO.unit(p.w)
                samples[x] = rgbe(SIMD3(Double(p.x) + Double(white), Double(p.y) + Double(white), Double(p.z) + Double(white)))
            }
            if compressed {
                output.removeAll(keepingCapacity: true)
                output.append(contentsOf: [2, 2, UInt8(width >> 8), UInt8(truncatingIfNeeded: width)])
                for c in 0..<4 { encodePlane(samples, channel: c, into: &output) }
                try file.write(contentsOf: output)
            } else {
                try samples.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
            }
        }
    }

    private static func rgbe(_ value: SIMD3<Double>) -> SIMD4<UInt8> {
        let maximum = scalbn(255.0, 119)
        func representable(_ x: Double) -> Double { x.isNaN ? 0 : clamp(x, 0, maximum) }
        let rgb = SIMD3(representable(value.x), representable(value.y), representable(value.z))
        var exponent: Int32 = 0
        let peak = max(rgb.x, rgb.y, rgb.z)
        _ = frexp(peak, &exponent)
        guard peak > 0, exponent >= -127 else { return .zero }
        let scale = scalbn(1.0, 8 - exponent)
        return SIMD4(UInt8(rgb.x * scale), UInt8(rgb.y * scale), UInt8(rgb.z * scale), UInt8(exponent + 128))
    }

    private static func encodePlane(_ row: [SIMD4<UInt8>], channel: Int, into output: inout Data) {
        func runLength(at start: Int) -> Int {
            let value = row[start][channel]
            var end = start + 1
            while end < min(start + 127, row.count), row[end][channel] == value { end += 1 }
            return end - start
        }

        var x = 0
        while x < row.count {
            let run = runLength(at: x)
            if run >= 4 {
                output.append(UInt8(128 + run))
                output.append(row[x][channel])
                x += run
            } else {
                let start = x
                x += run
                while x < min(row.count, start + 128) {
                    let next = runLength(at: x)
                    if next >= 4 { break }
                    x = min(x + next, start + 128)
                }
                output.append(UInt8(x - start))
                for i in start..<x { output.append(row[i][channel]) }
            }
        }
    }
}
