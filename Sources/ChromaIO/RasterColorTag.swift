import ChromaCore
import CoreGraphics
import Foundation
import PrismColorCore
import simd
import zlib

/// Color descriptions resolved from container metadata, independently of ImageIO's color space.
enum RasterColorTag {
    case icc(Data)
    case named(ColorProfile)
    case encoded(RGBEncoding, name: String, system: CFString? = nil)
    case hdr(CodedHDRRaster)

    static func read(_ data: Data, container: RasterICC.Container, recognizeHDR: Bool = true,
                     itemID: Int? = nil) throws -> Self? {
        switch container {
        case .png:
            return try png(data, recognizeHDR: recognizeHDR)
        case .heif:
            guard let property = try HEIFProfile.profile(in: data, includeCodedColor: true, itemID: itemID) else { return nil }
            if let icc = property.payload { return .icc(data.subdata(in: icc)) }
            let body = property.color.body
            guard body.count == 11 else { return nil }
            let start = body.lowerBound + 4
            guard data[start + 6] & 0x7f == 0,
                  let primaries = UInt8(exactly: RasterICC.number(data, start, 2)),
                  let transfer = UInt8(exactly: RasterICC.number(data, start + 2, 2)),
                  let matrix = UInt8(exactly: RasterICC.number(data, start + 4, 2)) else { return nil }
            return coded(SIMD4(primaries, transfer, matrix, data[start + 6] >> 7), png: false, recognizeHDR: recognizeHDR)
        default:
            return try RasterICC.read(data, container: container).map(Self.icc)
        }
    }

    func bytes(gray: Bool) throws -> Data? {
        let name: String
        let tone: GrayEncoding
        switch self {
        case .hdr:
            return nil
        case .icc(let bytes):
            return bytes
        case .named(let profile):
            guard gray else { return WorkingColorProfile.system(profile).bytes }
            name = "Grayscale sRGB"
            tone = try GrayEncoding(transfer: .sRGB)
        case .encoded(let encoding, let label, let system):
            if !gray {
                if let system, let profile = CGColorSpace(name: system)?.copyICCData() { return profile as Data }
                return try ICCWriter.rgb(encoding, description: label, copyright: "Chroma").bytes
            }
            name = "Grayscale " + label
            tone = encoding.tone
        }
        return try ICCWriter.gray(tone, description: name, copyright: "Chroma").bytes
    }

    private static func coded(_ values: SIMD4<UInt8>, png: Bool, recognizeHDR: Bool) -> Self? {
        guard values.z <= 17, values.z != 3,
              var signal = try? VideoSignalDescription(iccCICP: values),
              !png || (signal.matrix == .identity && signal.range == .full) else { return nil }
        // ImageIO applies HEIF/AVIF's matrix and range while decoding to RGB. PNG stores RGB directly.
        // A narrow-range PNG needs an extended transfer to retain undershoots and overshoots.
        signal.matrix = .identity
        if signal.transfer == .gamma22 || signal.transfer == .gamma28 {
            signal.gammaLevel = signal.transfer == .gamma22 ? 2.2 : 2.8
            signal.transfer = .unspecified
        }
        guard let encoding = signal.rgbEncoding() else { return nil }
        let space: String
        switch signal.primaries {
        case .bt709: space = "Rec. 709"
        case .bt2020: space = "Rec. 2020"
        case .p3D65: space = "P3 D65"
        default: space = "RGB"
        }
        if [.pq, .hlg].contains(encoding.tone.transfer) {
            return recognizeHDR ? .hdr(CodedHDRRaster(encoding: encoding, space: space, isHEIF: !png)) : nil
        }
        switch (signal.primaries, encoding.tone.transfer) {
        case (.bt709, .sRGB): return .named(.sRGB)
        case (.p3D65, .sRGB): return .named(.displayP3)
        case (.bt709, .bt709): return .encoded(encoding, name: space, system: CGColorSpace.itur_709)
        default: return .encoded(encoding, name: space)
        }
    }

    private static func png(_ data: Data, recognizeHDR: Bool) throws -> Self? {
        var offset = 8
        var chunks: [String: Range<Int>] = [:]
        var hasICC = false
        while offset <= data.count - 12 {
            let name = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            if name == "IDAT" || name == "IEND" { break }
            let count = RasterICC.number(data, offset, 4)
            guard count <= data.count - offset - 12 else { throw IOError.corrupt("invalid PNG chunk") }
            let body = offset + 8..<offset + 8 + count
            let expectedSize: Int
            switch name {
            case "cICP", "gAMA": expectedSize = 4
            case "sRGB": expectedSize = 1
            case "cHRM": expectedSize = 32
            default:
                if name == "iCCP" { hasICC = true }
                offset = body.upperBound + 4
                continue
            }
            // Check only the small metadata chunks this reader interprets.
            if count == expectedSize {
                let checksum = data.withUnsafeBytes { buffer in
                    crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress?.advanced(by: offset + 4), UInt32(count + 4))
                }
                if checksum == RasterICC.number(data, body.upperBound, 4) { chunks[name] = body }
            }
            offset = body.upperBound + 4
        }

        // PNG Third Edition §4.3 uses the first understood characterization in this order.
        if let body = chunks["cICP"] {
            let i = body.lowerBound
            if let tag = coded(SIMD4(data[i], data[i + 1], data[i + 2], data[i + 3]), png: true, recognizeHDR: recognizeHDR) {
                return tag
            }
        }
        if hasICC, let bytes = try RasterICC.read(data, container: .png) { return .icc(bytes) }
        if let body = chunks["sRGB"], data[body.lowerBound] <= 3 { return .named(.sRGB) }
        guard let body = chunks["gAMA"] else { return nil }
        let gamma = RasterICC.number(data, body.lowerBound, 4)
        let exponent = 100_000 / Double(gamma)
        // Extreme exponents are unusable as working curves at the supported integer depths.
        guard (0.1...10).contains(exponent) else { return nil }
        let rgb = [31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000]
        let xy = chunks["cHRM"].map { range in
            stride(from: range.lowerBound, to: range.upperBound, by: 4).map { RasterICC.number(data, $0, 4) }
        } ?? rgb
        if gamma == 45455, xy == rgb { return .named(.sRGB) }

        let points = stride(from: 0, to: 8, by: 2).map { i in
            Chromaticity(Double(xy[i]) / 100_000, Double(xy[i + 1]) / 100_000)
        }
        guard points.allSatisfy({ $0.x > 0 && $0.y > 0 && $0.x + $0.y <= 1 }) else { return nil }
        let primaries = simd_double3x3(columns: (points[1].xyz(), points[2].xyz(), points[3].xyz()))
        guard abs(primaries.determinant) > 1e-6,
              (primaries.inverse * points[0].xyz()).min() > 1e-5,
              let tone = try? GrayEncoding(white: points[0], transfer: .gamma(exponent)),
              let encoding = try? RGBEncoding(red: points[1], green: points[2], blue: points[3], tone: tone)
        else { return nil }
        return .encoded(encoding, name: "PNG Gamma")
    }
}
