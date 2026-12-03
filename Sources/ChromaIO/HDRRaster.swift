import ChromaCore
import Foundation
import PrismColorCore
import simd

/// Native RGB chromaticities, before ICC chromatic adaptation to D50.
struct HDRChromaticities: Sendable {
    let red, green, blue, white: Chromaticity

    static let exr = Self(red: .init(0.64, 0.33), green: .init(0.30, 0.60), blue: .init(0.15, 0.06), white: .d65)
    static let radiance = Self(red: .init(0.640, 0.330), green: .init(0.290, 0.600), blue: .init(0.150, 0.060),
                               white: .init(1.0 / 3.0, 1.0 / 3.0))

    init(red: Chromaticity, green: Chromaticity, blue: Chromaticity, white: Chromaticity) {
        (self.red, self.green, self.blue, self.white) = (red, green, blue, white)
    }

    init(_ values: [Double]) throws {
        guard values.count == 8, values.allSatisfy({ $0.isFinite && abs($0) <= 4 }), values[7] > 0 else {
            throw IOError.corrupt("invalid RGB chromaticities")
        }
        self.init(red: .init(values[0], values[1]), green: .init(values[2], values[3]),
                  blue: .init(values[4], values[5]), white: .init(values[6], values[7]))
    }

    var values: [Double] { [red.x, red.y, green.x, green.y, blue.x, blue.y, white.x, white.y] }

    func profile(name: String, origin: WorkingColorProfile.Origin) throws -> WorkingColorProfile {
        do {
            let encoding = try RGBEncoding(red: red, green: green, blue: blue,
                                           tone: GrayEncoding(white: white, transfer: .gamma(1)))
            let icc = try ICCWriter.rgb(encoding, description: name, copyright: "Chroma")
            return try WorkingColorProfile(bytes: icc.bytes, origin: origin)
        } catch {
            throw IOError.corrupt("invalid RGB chromaticities")
        }
    }

    init?(profile: WorkingColorProfile) {
        switch profile.legacyName {
        case .sRGB: self = .exr; return
        case .displayP3:
            self = Self(red: .init(0.68, 0.32), green: .init(0.265, 0.69), blue: .init(0.15, 0.06), white: .d65)
            return
        case .adobeRGB:
            self = Self(red: .init(0.64, 0.33), green: .init(0.21, 0.71), blue: .init(0.15, 0.06), white: .d65)
            return
        case nil: break
        }

        let icc = profile.icc
        guard let r = icc.colorants["rXYZ"], let g = icc.colorants["gXYZ"], let b = icc.colorants["bXYZ"] else { return nil }
        let unadapt: simd_double3x3
        if let chad = icc.chad, chad.count == 9 {
            let adapt = simd_double3x3(rows: [
                [chad[0], chad[1], chad[2]], [chad[3], chad[4], chad[5]], [chad[6], chad[7], chad[8]],
            ])
            guard adapt.determinant.isFinite, adapt.determinant != 0 else { return nil }
            unadapt = adapt.inverse
        } else if let white = icc.whitePoint, white.y > 0 {
            unadapt = Colorimetry.bradford(from: Colorimetry.d50, to: white / white.y)
        } else {
            unadapt = matrix_identity_double3x3
        }
        guard let red = Chromaticity(xyz: unadapt * r),
              let green = Chromaticity(xyz: unadapt * g),
              let blue = Chromaticity(xyz: unadapt * b),
              let white = Chromaticity(xyz: unadapt * Colorimetry.d50),
              let xy = try? Self([red.x, red.y, green.x, green.y, blue.x, blue.y, white.x, white.y]) else { return nil }
        self = xy
    }
}

enum HDRRaster {
    static let exrType = "com.ilm.openexr-image"
    static let radianceType = "public.radiance"

    static func document(size: IntSize, profile: WorkingColorProfile, surface: TiledSurface, at offset: IntPoint = .zero) -> Document {
        var layer = Layer(name: "Background", content: .pixels(RasterContent(surface: surface, offset: offset)))
        layer.locks = [.position]
        return Document(size: size, workingProfile: profile, pixelFormat: .rgba32f, layers: [layer])
    }

    static func checkSize(_ size: IntSize) throws {
        guard !size.isEmpty, size.width <= 300_000, size.height <= 300_000 else {
            throw IOError.corrupt("invalid HDR image dimensions")
        }
        let paddedWidth = ((size.width + Tile.size - 1) / Tile.size) * Tile.size
        let paddedHeight = ((size.height + Tile.size - 1) / Tile.size) * Tile.size
        _ = try FileIO.rasterByteCount(width: paddedWidth, height: paddedHeight, stride: 16)
    }

    static func read(_ data: Data, extension ext: String = "") throws -> Document? {
        if ext == "exr" || data.starts(with: OpenEXR.magic) { return try OpenEXR.read(data) }
        if ext == "hdr" || data.starts(with: "#?RADIANCE".utf8) || data.starts(with: "#?RGBE".utf8) {
            return try Radiance.read(data)
        }
        return nil
    }

    static func write(_ source: any CompositeBandSource, profile: WorkingColorProfile, format: ExportFormat,
                      options: ExportOptions, bitDepth: BitDepth, to url: URL) throws {
        try checkSize(source.size)
        let bands: any CompositeBandSource
        if options.scale == 1 {
            bands = source
        } else {
            let scale = options.scale
            guard scale.isFinite, scale > 0,
                  let width = Int(exactly: (Double(source.size.width) * scale).rounded()),
                  let height = Int(exactly: (Double(source.size.height) * scale).rounded()),
                  (try? checkSize(IntSize(width: max(1, width), height: max(1, height)))) != nil else {
                throw IOError.writeFailed("invalid HDR export dimensions or scale")
            }
            bands = try Exact16ExportBands(source, scale: scale)
        }
        let light = try LinearExport(profile)
        try FileIO.atomically(to: url) { file in
            switch format {
            case .exr:
                let precision = options.exrPrecision ?? (bitDepth == .thirtyTwo ? .full : .half)
                try OpenEXR.write(bands, light: light, half: precision == .half, to: file)
            case .hdr: try Radiance.write(bands, light: light, to: file)
            default: throw IOError.unsupportedFormat(format.displayName)
            }
        }
    }

    static func forEachRow(_ source: any CompositeBandSource, _ body: (CompositeBand, Int) throws -> Void) throws {
        var y = 0
        while y < source.size.height {
            try Task.checkCancellation()
            let first = y
            try source.withBand(containing: first) { band in
                guard band.rows.contains(first), band.rows.upperBound <= source.size.height else {
                    throw IOError.writeFailed("the compositor returned an invalid HDR band")
                }
                for row in first..<band.rows.upperBound { try body(band, row) }
                y = band.rows.upperBound
            }
            guard y > first else { throw IOError.writeFailed("the compositor did not supply HDR pixels") }
        }
    }
}

/// Linearizes encoded samples in the profile's own RGB primaries. Profiles described only
/// by lookup tables use an ICC conversion to linear sRGB when no separable RGB encoding exists.
struct LinearExport {
    private enum Transfer {
        case unchanged
        case curves([ToneCurve])
        case icc(ICCConversion)
    }

    let chromaticities: HDRChromaticities
    private let transfer: Transfer

    init(_ profile: WorkingColorProfile) throws {
        let rgb = profile.rgbRepresentation
        let icc = rgb.icc
        let curves = ["rTRC", "gTRC", "bTRC"].compactMap { icc.toneCurves[$0] }
        let hasLookup = icc.tagSignatures.contains { $0.hasPrefix("A2B") || $0.hasPrefix("D2B") }
        if !hasLookup, curves.count == 3, let xy = HDRChromaticities(profile: rgb) {
            chromaticities = xy
            transfer = curves.allSatisfy(Self.isLinear) ? .unchanged : .curves(curves)
        } else {
            chromaticities = .exr
            let destination = try chromaticities.profile(name: "Linear RGB", origin: .assigned)
            transfer = .icc(try ICCConversion(from: profile.icc, to: destination.icc,
                                             intent: .relativeColorimetric, policy: .chroma))
        }
    }

    private static func isLinear(_ curve: ToneCurve) -> Bool {
        switch curve {
        case .identity, .gamma(1): true
        case .parametric(let p): p.type == 0 && p.parameters == [1]
        case .sampled(let samples):
            samples.count > 1 && samples.enumerated().allSatisfy {
                UInt64($0.element) * UInt64(samples.count - 1) == UInt64($0.offset) * 65535
            }
        default: false
        }
    }

    func pixel(_ p: SIMD4<Float>) throws -> SIMD4<Float> {
        let rgb: SIMD3<Double>
        switch transfer {
        case .unchanged: return p
        case .curves(let curves):
            guard p.w > 0 else { return p }
            let alpha = Double(p.w)
            rgb = SIMD3(Self.decode(Double(p.x) / alpha, curves[0]), Self.decode(Double(p.y) / alpha, curves[1]),
                        Self.decode(Double(p.z) / alpha, curves[2]))
        case .icc(let conversion):
            guard p.w > 0 else { return p }
            rgb = try conversion.linearRGB(SIMD4(Double(p.x), Double(p.y), Double(p.z), 0) / Double(p.w))
        }
        return SIMD4(Float(rgb.x * Double(p.w)), Float(rgb.y * Double(p.w)), Float(rgb.z * Double(p.w)), p.w)
    }

    private static func decode(_ value: Double, _ curve: ToneCurve) -> Double {
        switch curve {
        case .identity: return value
        case .gamma(let gamma): return TransferFunction.gamma(gamma).decode(value)
        case .parametric(let p): return TransferFunction.parametric(p).decode(value)
        case .sampled(let samples):
            guard value.isFinite, samples.count > 1 else { return value }
            let last = samples.count - 1
            let position = value * Double(last)
            let i = Int(clamp(position.rounded(.down), 0, Double(last - 1)))
            let a = Double(samples[i]), b = Double(samples[i + 1])
            return (a + (b - a) * (position - Double(i))) / 65535
        }
    }
}

extension DocumentIO {
    /// Exact Float32 rows for a document whose visible picture already is a single raster.
    package static func directFloatExportSource(_ document: Document) -> (any CompositeBandSource)? {
        guard document.colorMode == .rgb, let raster = directWorkingRaster(document), raster.surface.format == .rgba32f,
              (try? HDRRaster.checkSize(document.size)) != nil else { return nil }
        return FloatRasterBands(raster, size: document.size)
    }
}

private final class FloatRasterBands: CompositeBandSource {
    let size: IntSize
    private let raster: RasterContent
    private let bandHeight: Int
    private var rows = 0..<0
    private var pixels: [SIMD4<Float>] = []

    init(_ raster: RasterContent, size: IntSize) {
        self.raster = raster
        self.size = size
        bandHeight = max(1, min(Tile.size, (4 << 20) / (size.width * 16)))
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if !rows.contains(row) {
            let start = row / bandHeight * bandHeight
            rows = start..<min(start + bandHeight, size.height)
            pixels = raster.readFloatPixels(in: IntRect(x: 0, y: start, width: size.width, height: rows.count))
        }
        try pixels.withUnsafeBytes { bytes in
            var band = CompositeBand(rows: rows, bytesPerRow: size.width * 16, pixels: bytes)
            band.format = .rgba32f
            try consume(band)
        }
    }
}
