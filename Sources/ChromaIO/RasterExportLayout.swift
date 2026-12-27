import ChromaCore
import CoreGraphics
import Foundation
import simd

/// Format-dependent sample conversion shared by the flat and streamed ImageIO inputs.
struct RasterExportLayout {
    private let space: CGColorSpace
    let depth: Int
    private let opaque: Bool
    private let premultiply: Bool
    private let mode: ColorMode
    private let channels: Int
    let exportProfile: WorkingColorProfile
    private let gray: GrayWorkingSpace?
    private let untaggedGrayAsRGB: Bool

    init(format: ExportFormat, profile: WorkingColorProfile, options: ExportOptions, documentMode: ColorMode = .rgb,
         bitDepth: BitDepth = .eight) throws {
        let grayOutput = documentMode == .grayscale && (format == .jpeg || format == .png)
        let mode = format == .tiff || grayOutput ? documentMode : .rgb
        self.mode = mode
        // ImageIO encodes 16-bit AVIF input as 10-bit color with an independent alpha plane.
        let requested = options.sixteenBit && (format == .png || format == .tiff || format == .avif) ? 16 : 8
        depth = format == .tiff ? (mode == .bitmap ? 1 : max(bitDepth.rawValue, requested)) : requested
        let monochrome = mode == .grayscale || mode == .bitmap
        // Float Gray holds neutral RGB codes. Derive the single-channel curve for tagged
        // gray files and for conversion to sRGB when an RGB-only export omits its tag.
        let needsGrayTag = monochrome && options.embedColorProfile
        let needsSRGB = mode == .rgb && !options.embedColorProfile
        let outputGray: WorkingColorProfile?
        if documentMode == .grayscale, bitDepth == .thirtyTwo, profile.origin != .assumed,
           !profile.intentionallyUntagged, needsGrayTag || needsSRGB {
            outputGray = try WorkingColorProfile(bytes: PSDFloatGray.grayICC(profile), origin: profile.origin)
        } else {
            outputGray = profile.graySpace == nil ? nil : profile
        }
        gray = outputGray?.graySpace
        exportProfile = monochrome ? (outputGray ?? .genericGray()) : profile.rgbRepresentation
        untaggedGrayAsRGB = gray != nil && needsSRGB
        // These encoders can convert tagged RGB to sRGB. Pass device codes and attach
        // the profile to the resulting container without changing its pixels.
        let tagsAfterEncoding = format == .bmp || format == .gif || format == .webp
        if options.embedColorProfile && !tagsAfterEncoding {
            space = exportProfile.cgColorSpace
        } else {
            space = monochrome ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        }
        opaque = format == .jpeg || format == .bmp || mode == .bitmap
        channels = mode == .rgb ? 4 : space.numberOfComponents + (opaque ? 0 : 1)
        // GIF, HEIC and WebP encoders require premultiplied input for transparency. AVIF takes straight input,
        // which keeps the color of faint pixels.
        premultiply = format == .gif || format == .heic || format == .webp
    }

    /// Opaque device samples. Native CMYK bands carry inks in place of RGBA.
    init(opaqueDocument document: Document, depth: Int) throws {
        let profile = document.colorProfile
        gray = profile.graySpace
        mode = document.colorMode == .cmyk ? .cmyk : (gray == nil ? .rgb : .grayscale)
        self.depth = depth
        exportProfile = profile
        untaggedGrayAsRGB = false
        if mode == .cmyk {
            guard let inks = document.cmykProfile else { throw CMYKDocumentError.missingProfile }
            space = inks.colorSpace
        } else {
            space = profile.cgColorSpace
        }
        opaque = true
        premultiply = false
        channels = mode == .grayscale ? 1 : 4
    }

    var colorChannels: Int { space.numberOfComponents }

    /// Convert serial bands into packed, big-endian device rows for the file writers.
    func writePackedRows(_ source: any CompositeBandSource, emit: (Data, Bool) throws -> Void) throws {
        let width = source.size.width
        var bytes = Data(count: rowBytes(width))
        var y = 0
        while y < source.size.height {
            try source.withBand(containing: y) { band in
                let bandOpaque = opaque || band.isOpaque(width: width)
                for row in band.rows {
                    try Task.checkCancellation()
                    bytes.withUnsafeMutableBytes { raw in
                        convertRow(width: width, into: raw, from: band, row: row)
                        if depth == 16 {
                            let words = raw.bindMemory(to: UInt16.self)
                            for i in words.indices { words[i] = UInt16(littleEndian: words[i]).bigEndian }
                        } else if depth == 32 {
                            let words = raw.bindMemory(to: UInt32.self)
                            for i in words.indices { words[i] = UInt32(littleEndian: words[i]).bigEndian }
                        }
                    }
                    try emit(bytes, bandOpaque)
                }
                y = band.rows.upperBound
            }
        }
    }

    private var bitsPerPixel: Int { channels * depth }

    func rowBytes(_ width: Int) -> Int { (width * bitsPerPixel + 7) / 8 }

    func image(size: IntSize, provider: CGDataProvider?) -> CGImage? {
        guard let provider else { return nil }
        let alpha: CGImageAlphaInfo = opaque ? (mode == .rgb ? .noneSkipLast : .none) : (premultiply ? .premultipliedLast : .last)
        var layout = CGBitmapInfo(rawValue: alpha.rawValue)
        if depth == 16 { layout.insert(.byteOrder16Little) }
        if depth == 32 { layout.formUnion([.byteOrder32Little, .floatComponents]) }
        return CGImage(width: size.width, height: size.height, bitsPerComponent: depth, bitsPerPixel: bitsPerPixel,
                       bytesPerRow: rowBytes(size.width), space: space,
                       bitmapInfo: layout, provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    func convertRow(width: Int, into output: UnsafeMutableRawBufferPointer, from band: CompositeBand, row: Int) {
        if band.format == .rgba16f, mode == .rgb, gray == nil, depth < 32 {
            convert(band.row(row), count: width, to: output.bindMemory(to: UInt8.self).baseAddress!)
        } else if band.format == .rgba32f, mode == .rgb, gray == nil, depth < 32, !opaque, !premultiply {
            let input = band.pixels.baseAddress! + (row - band.rows.lowerBound) * band.bytesPerRow
            convertStraightRGB(input.assumingMemoryBound(to: SIMD4<Float>.self), count: width, into: output)
        } else if band.format == .rgba32f, opaque, gray == nil, depth < 32, mode == .rgb || mode == .cmyk {
            let input = band.pixels.baseAddress! + (row - band.rows.lowerBound) * band.bytesPerRow
            convertOpaque(input.assumingMemoryBound(to: SIMD4<Float>.self), count: width, into: output)
        } else {
            convertRow(width: width, into: output) { band.pixel(x: $0, y: row) }
        }
    }

    // Exact composites supply associated Float32 rows. Resolve their device codes
    // as one RGBA vector before entering the ImageIO encoder.
    private func convertStraightRGB(_ input: UnsafePointer<SIMD4<Float>>, count: Int,
                                    into output: UnsafeMutableRawBufferPointer) {
        @inline(__always) func straight(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
            guard pixel.w > 0 else { return .zero }
            var value = pixel / pixel.w
            value.w = pixel.w
            value.replace(with: Float.zero, where: value .!= value)
            return simd_clamp(value, .zero, SIMD4(repeating: 1))
        }
        if depth == 8 {
            let bytes = output.bindMemory(to: SIMD4<UInt8>.self)
            for x in 0..<count {
                bytes[x] = simd_uchar_sat((straight(input[x]) * 255).rounded(.toNearestOrAwayFromZero))
            }
        } else {
            let words = output.bindMemory(to: SIMD4<UInt16>.self)
            for x in 0..<count {
                words[x] = Exact16.quantize(straight(input[x]))
            }
        }
    }

    /// Associated RGB over white. Inks are already what white paper takes.
    private func convertOpaque(_ input: UnsafePointer<SIMD4<Float>>, count: Int, into output: UnsafeMutableRawBufferPointer) {
        @inline(__always) func onPaper(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
            var value = mode == .cmyk ? pixel : pixel + (1 - RasterIO.unit(pixel.w))
            if mode != .cmyk { value.w = 1 }
            value.replace(with: Float.zero, where: value .!= value)
            return simd_clamp(value, .zero, SIMD4(repeating: 1))
        }
        if depth == 8 {
            let bytes = output.bindMemory(to: SIMD4<UInt8>.self)
            for x in 0..<count { bytes[x] = simd_uchar_sat((onPaper(input[x]) * 255).rounded(.toNearestOrAwayFromZero)) }
        } else {
            let words = output.bindMemory(to: SIMD4<UInt16>.self)
            for x in 0..<count { words[x] = Exact16.quantize(onPaper(input[x])) }
        }
    }

    private func convertRow(width: Int, into output: UnsafeMutableRawBufferPointer,
                            pixel: (Int) -> SIMD4<Float>) {
        if mode == .bitmap { output.initializeMemory(as: UInt8.self, repeating: 0) }
        for x in 0..<width {
            let p = pixel(x)
            let alpha = RasterIO.unit(p.w)
            if mode == .bitmap {
                // BlackIsZero: ImageIO expects a set bit for white.
                if p.x + 1 - alpha >= 0.5 { output[x / 8] |= UInt8(0x80 >> (x % 8)) }
                continue
            }
            var straight = RGBA(premultiplied: p)
            if let gray {
                straight = gray.constrain(straight)
                if untaggedGrayAsRGB { straight = gray.previewInChrome(straight) }
            }
            let color = gray == nil ? p : straight.premultiplied
            for component in 0..<channels {
                let value: Float
                if component == space.numberOfComponents {
                    value = opaque ? 1 : alpha
                } else if opaque {
                    value = color[component] + 1 - alpha
                } else {
                    value = premultiply ? color[component] : straight.simd[component]
                }
                let offset = (x * channels + component) * (depth / 8)
                switch depth {
                case 8: output[offset] = UInt8((RasterIO.unit(value) * 255).rounded())
                case 16:
                    output.storeBytes(of: UInt16((RasterIO.unit(value) * 65535).rounded()).littleEndian,
                                      toByteOffset: offset, as: UInt16.self)
                default:
                    output.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: offset, as: UInt32.self)
                }
            }
        }
    }

    func convert(_ pixels: UnsafePointer<Float16>, count: Int, to bytes: UnsafeMutablePointer<UInt8>) {
        if mode != .rgb || gray != nil {
            let output = UnsafeMutableRawBufferPointer(start: bytes, count: rowBytes(count))
            convertRow(width: count, into: output) { index in
                let i = index * 4
                return SIMD4(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]), Float(pixels[i + 3]))
            }
            return
        }
        let bytesPerComponent = depth / 8
        let limit: Float = depth == 16 ? 65535 : 255
        for i in stride(from: 0, to: count * 4, by: 4) {
            let alpha = RasterIO.unit(Float(pixels[i + 3]))
            for component in 0..<4 {
                let v = Float(pixels[i + component])
                let adjusted: Float
                if component == 3 { adjusted = opaque ? 1 : alpha }
                else if opaque { adjusted = v + (1 - alpha) }
                else if premultiply { adjusted = v }
                else { adjusted = alpha > 0 ? v / alpha : 0 }
                let integer = UInt16((RasterIO.unit(adjusted) * limit).rounded())
                let offset = (i + component) * bytesPerComponent
                bytes[offset] = UInt8(truncatingIfNeeded: integer)
                if depth == 16 { bytes[offset + 1] = UInt8(integer >> 8) }
            }
        }
    }
}
