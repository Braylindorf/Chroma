import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum RasterIO {
    private static var sourceOptions: CFDictionary { [kCGImageSourceShouldAllowFloat: true] as CFDictionary }

    static func read(_ url: URL, labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                     labConversion: InkConversionSettings = .init()) throws -> Document {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if let hdr = try HDRRaster.read(data, extension: url.pathExtension.lowercased()) { return hdr }
        if let exact = try exactRows(data) { return exact }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              CGImageSourceGetType(source) != nil else {
            throw IOError.unsupportedFormat(url.pathExtension)
        }
        return try read(source, data: data, labProfile: labProfile, labConversion: labConversion)
    }

    private static func exactRows(_ data: Data) throws -> Document? {
        // ImageIO also accepts some files outside the strict row decoders' layout and validation rules. It fills
        // damaged TIFF blocks with blank pixels, so those fail here instead.
        do {
            return try Exact16PNG.read(data) ?? Exact16TIFF.read(data)
        } catch let damage as Exact16TIFF.DamagedBlock {
            throw damage.reason
        } catch {
            return nil
        }
    }

    static func readTransferImage(_ data: Data, labTransfer: LabImageTransfer? = nil) throws -> Document {
        if let hdr = try HDRRaster.read(data) { return hdr }
        if let exact = try exactRows(data) { return exact }
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            throw IOError.corrupt("ImageIO could not read the clipboard image")
        }
        if let labTransfer, RasterICC.Container(CGImageSourceGetType(source).map { $0 as String } ?? "") == .tiff {
            let (image, properties) = try image(from: source)
            if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let photometric = tiff[kCGImagePropertyTIFFPhotometricInterpretation] as? Int, [8, 9].contains(photometric) {
                return try labTransfer.decodedTIFF(image, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                                                   photometric: photometric)
            }
            return try read(source, data: data, decodedImage: (image, properties), preserveClipboardPrecision: true)
        }
        return try read(source, data: data, preserveClipboardPrecision: true)
    }

    private static func read(_ source: CGImageSource, data: Data,
                             decodedImage: (CGImage, [CFString: Any])? = nil, preserveClipboardPrecision: Bool = false,
                             labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                             labConversion: InkConversionSettings = .init()) throws -> Document {
        let type = CGImageSourceGetType(source).map { $0 as String } ?? ""
        let container = RasterICC.Container(type)
        if container == .tiff, let lab = try TIFFLab.read(data, profile: labProfile, settings: labConversion) {
            return lab
        }
        let hasAlternateColorTags = container == .png || container == .heif
        var colorTag = hasAlternateColorTags ? try RasterColorTag.read(data, container: container) : nil
        if case .hdr(let hdr) = colorTag {
            if let document = try? readHDR(hdr, from: source) { return document }
            colorTag = try RasterColorTag.read(data, container: container, recognizeHDR: false)
        }
        let (image, properties) = try decodedImage ?? image(from: source)
        if image.colorSpace?.model == .cmyk || properties[kCGImagePropertyColorModel] as? String == "CMYK" {
            guard image.colorSpace?.model == .cmyk, CGImageSourceGetType(source) == UTType.tiff.identifier as CFString else {
                throw IOError.unsupportedFormat("native CMYK requires a TIFF, layered PSD or Chroma document")
            }
            let icc = try TIFFProfile.read(data)
            return try CMYKTIFF.read(image, icc: icc, properties: properties)
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        // ImageIO may expand packed bilevel TIFF data into 8-bit Gray, including with an ICC tag.
        let bilevelTIFF = container == .tiff && (try? TIFFDirectory(data))?.short(258, in: data) == 1
        let pngGray = container == .png && data.count > 25 && [0, 4].contains(data[25])
        let tiffGray = container == .tiff
            && (tiff?[kCGImagePropertyTIFFPhotometricInterpretation] as? Int).map { $0 == 0 || $0 == 1 } == true
        let jpegGray = container == .jpeg ? try RasterICC.jpegProfile(in: data).components == 1 : false
        let monochrome = image.colorSpace?.model == .monochrome || pngGray || tiffGray || jpegGray
        let mode: ColorMode = switch (monochrome, image.colorSpace?.model) {
        case (true, _):
            !preserveClipboardPrecision && (image.bitsPerComponent == 1 || bilevelTIFF)
                ? .bitmap : .grayscale
        case (_, .lab): throw IOError.unsupportedFormat("Lab samples without a supported TIFF encoding")
        default: .rgb
        }
        let depth = max(image.bitsPerComponent, properties[kCGImagePropertyDepth] as? Int ?? 0)
        let floating = image.bitmapInfo.contains(.floatComponents)
        let sourceDepth: BitDepth = depth > 16 || floating ? .thirtyTwo : (depth > 8 ? .sixteen : .eight)
        let bitDepth: BitDepth = mode == .bitmap ? .one : mode.clampedDepth(sourceDepth)
        let format = mode.pixelFormat(for: bitDepth)
        let size = ImageTiles.orientedSize(width: image.width, height: image.height, orientation: orientation)
        let profile: WorkingColorProfile
        if mode == .rgb || (mode == .grayscale && bitDepth != .thirtyTwo) {
            let gray = mode == .grayscale
            let bytes = hasAlternateColorTags ? try colorTag?.bytes(gray: gray) : try RasterICC.read(data, container: container)
            profile = try fileProfile(bytes, gray: gray, container: container, properties: properties, depth: bitDepth)
        } else {
            profile = .system(workingProfile(image.colorSpace, label: properties[kCGImagePropertyProfileName] as? String))
        }
        let working = profile.cgColorSpace
        let space = bitDepth == .thirtyTwo ? CGColorSpaceCreateExtended(working) ?? working : working
        let decoded = mode == .rgb ? try preservingTag(image, colorSpace: space) : image
        let surface: TiledSurface
        let planarAlpha = format == .rgba16u && container == .tiff && image.bitsPerComponent == 16
            ? try Planar16TIFF.alpha(in: data, size: IntSize(width: image.width, height: image.height), gray: monochrome)
            : nil
        if format == .rgba16u, !preserveClipboardPrecision || planarAlpha != nil {
            if let direct = ImageTiles.decodedSamples(image, size: size, orientation: orientation, format: format,
                                                      planarAlpha: planarAlpha) {
                surface = direct
            } else if mode == .rgb {
                // Expanded ImageIO layouts that have no packed RGB provider can be drawn at Float32.
                // This uses the source's own profile and rounds to UInt16 only at the storage boundary.
                surface = try ImageTiles.decode(decoded, orientation: orientation, format: .rgba32f, colorSpace: space)
                    .converted(to: format)
            } else {
                throw IOError.corrupt("ImageIO did not expose the grayscale device samples")
            }
        } else if preserveClipboardPrecision, mode == .rgb || mode == .grayscale {
            let associated = [.premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
            let format: PixelFormat = switch bitDepth {
            case .sixteen: associated || image.bitmapInfo.contains(.floatComponents) ? .rgba32f : .rgba16u
            case .eight: associated ? .rgba32f : .rgba8
            default: bitDepth.pixelFormat
            }
            if let direct = ImageTiles.decodedSamples(decoded, size: size, orientation: orientation, format: format,
                                                       preserveClipboardPrecision: true) {
                surface = direct
            } else if mode == .rgb {
                // ColorSync's Float32 context also covers indexed and expanded representations.
                surface = try ImageTiles.decode(decoded, orientation: orientation, format: .rgba32f, colorSpace: space)
            } else {
                throw IOError.corrupt("ImageIO did not expose the grayscale device samples")
            }
        } else if container == .tiff, mode != .bitmap,
                  let direct = ImageTiles.decodedSamples(decoded, size: size, orientation: orientation, format: format) {
            surface = direct
        } else if profile.graySpace != nil {
            guard let gray = ImageTiles.decodedSamples(image, size: size, orientation: orientation, format: format),
                  image.colorSpace?.model == .monochrome else {
                throw IOError.corrupt("ImageIO did not expose the grayscale device samples")
            }
            surface = gray
        } else {
            surface = try ImageTiles.decode(decoded, orientation: orientation, format: format, colorSpace: space)
        }
        var background = Layer(name: "Background", content: .pixels(RasterContent(surface: surface)))
        background.locks = [.position]
        var document = Document(size: size, resolution: resolution(properties),
                                workingProfile: profile, pixelFormat: surface.format, layers: [background])
        document.colorMode = mode
        document.bitDepth = bitDepth
        return document
    }

    static func decode(_ data: Data, profile: WorkingColorProfile) -> PixelBuffer? {
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        return try? {
            if profile.graySpace != nil {
                let input = try read(source, data: data)
                guard input.colorMode != .cmyk, let raster = input.activeLayer?.raster else { return nil }
                return try profile.convertIncomingGray(raster.read(documentRect: input.bounds), from: input.colorProfile)
            }
            let container = RasterICC.Container(CGImageSourceGetType(source).map { $0 as String } ?? "")
            let hasAlternateColorTags = container == .png || container == .heif
            var tag = hasAlternateColorTags ? try? RasterColorTag.read(data, container: container) : nil
            if case .hdr(let hdr) = tag {
                if let input = try? readHDR(hdr, from: source), let raster = input.activeLayer?.raster,
                   let converted = try? raster.transferring(from: input.colorProfile, to: profile, format: .rgba32f,
                                                            settings: .init()) {
                    return converted.read(documentRect: input.bounds)
                }
                tag = nil
            }
            let (image, properties) = try image(from: source)
            guard image.colorSpace?.model == .rgb || image.colorSpace?.model == .indexed else {
                return try decode(image, properties: properties, profile: profile)
            }
            let bytes = try (tag ?? RasterColorTag.read(data, container: container, recognizeHDR: false))?.bytes(gray: false)
            let original = try fileProfile(bytes, gray: false, container: container, properties: properties)
            return try decode(preservingTag(image, colorSpace: original.cgColorSpace), properties: properties, profile: profile)
        }()
    }

    private static func fileProfile(_ bytes: Data?, gray: Bool, container: RasterICC.Container,
                                    properties: [CFString: Any], depth: BitDepth = .eight) throws -> WorkingColorProfile {
        if bytes == nil, container == .other, properties[kCGImagePropertyProfileName] != nil {
            let extraction = gray ? "the grayscale ICC profile" : "an exact embedded ICC profile"
            throw IOError.unsupportedFormat("extracting \(extraction) from this image container")
        }
        return try gray ? .fileGray(bytes, depth: depth) : .fileRGB(bytes, depth: depth)
    }

    /// Retags provider samples without color matching. This also covers files whose ICC was normalized by ImageIO.
    private static func preservingTag(_ image: CGImage, colorSpace: CGColorSpace) throws -> CGImage {
        if image.colorSpace == colorSpace { return image }
        let target: CGColorSpace
        if let indexed = image.colorSpace, indexed.model == .indexed {
            if indexed.baseColorSpace == colorSpace { return image }
            let channels = colorSpace.numberOfComponents
            guard channels == 3, indexed.baseColorSpace?.numberOfComponents == channels,
                  let table = indexed.colorTable, !table.isEmpty,
                  table.count.isMultiple(of: channels),
                  let retagged = CGColorSpace(indexedBaseSpace: colorSpace, last: table.count / channels - 1,
                                              colorTable: table) else {
                throw IOError.corrupt("could not attach the RGB profile to the indexed colors")
            }
            target = retagged
        } else {
            target = colorSpace
        }
        guard let tagged = image.copy(colorSpace: target) else {
            throw IOError.corrupt("could not attach the working profile to the decoded samples")
        }
        return tagged
    }

    private static func readHDR(_ hdr: CodedHDRRaster, from source: CGImageSource) throws -> Document? {
        let options = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR,
                       kCGImageSourceShouldAllowFloat: true,
                       kCGImageSourceGenerateImageSpecificLumaScaling: false] as CFDictionary
        let (image, properties) = try image(from: source, options: options)
        guard let depth = properties[kCGImagePropertyDepth] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return try hdr.document(from: image, depth: depth, orientation: orientation, resolution: resolution(properties))
    }

    private static func resolution(_ properties: [CFString: Any]) -> Double {
        let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? properties[kCGImagePropertyDPIHeight] as? Double
        return dpi.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 72
    }

    private static func image(from source: CGImageSource, options: CFDictionary? = nil) throws -> (CGImage, [CFString: Any]) {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        if let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            _ = try FileIO.rasterByteCount(width: width, height: height, stride: PixelBuffer.bytesPerPixel)
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options ?? sourceOptions),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else {
            throw IOError.corrupt("ImageIO could not decode the image")
        }
        return (image, properties)
    }

    static func workingProfile(_ space: CGColorSpace?, label: String? = nil) -> ColorProfile {
        guard let space, space.model == .rgb else { return .sRGB }
        let name = "\(space.name.map { $0 as String } ?? "") \(label ?? "")".lowercased()
        if space == ColorProfile.adobeRGB.cgColorSpace || name.contains("adobe") && name.contains("rgb") {
            return .adobeRGB
        }
        if name.contains("srgb") { return .sRGB }
        if space == ColorProfile.displayP3.cgColorSpace || space.isWideGamutRGB
            || ["p3", "2020", "prophoto", "romm"].contains(where: name.contains) {
            return .displayP3
        }
        return .sRGB
    }

    private static func decode(_ image: CGImage, properties: [CFString: Any], profile: WorkingColorProfile) throws -> PixelBuffer {
        _ = try FileIO.rasterByteCount(width: image.width, height: image.height, stride: PixelBuffer.bytesPerPixel)
        guard let pixels = PixelBuffer(cgImage: image, colorSpace: profile.cgColorSpace) else {
            throw IOError.corrupt("could not convert the image into the working color space")
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        guard (2...8).contains(orientation) else { return pixels }

        let w = pixels.width
        let h = pixels.height
        let swapped = orientation >= 5
        var result = PixelBuffer(width: swapped ? h : w, height: swapped ? w : h)
        let outputWidth = result.width
        pixels.data.withUnsafeBufferPointer { src in
            result.data.withUnsafeMutableBufferPointer { dst in
                guard let source = src.baseAddress, let target = dst.baseAddress else { return }
                for y in 0..<h {
                    for x in 0..<w {
                        let point: (Int, Int) = switch orientation {
                        case 2: (w - 1 - x, y)
                        case 3: (w - 1 - x, h - 1 - y)
                        case 4: (x, h - 1 - y)
                        case 5: (y, x)
                        case 6: (h - 1 - y, x)
                        case 7: (h - 1 - y, w - 1 - x)
                        default: (y, w - 1 - x)
                        }
                        target.advanced(by: (point.1 * outputWidth + point.0) * 4)
                            .update(from: source.advanced(by: (y * w + x) * 4), count: 4)
                    }
                }
            }
        }
        return result
    }

    static func scaled(_ pixels: PixelBuffer, profile: WorkingColorProfile, scale: Double) throws -> PixelBuffer {
        guard scale.isFinite, scale > 0, !pixels.size.isEmpty,
              let w = Int(exactly: (Double(pixels.width) * scale).rounded()),
              let h = Int(exactly: (Double(pixels.height) * scale).rounded()) else {
            throw IOError.writeFailed("invalid export scale or image size")
        }
        let size = IntSize(width: max(1, w), height: max(1, h))
        guard size != pixels.size else { return pixels }
        guard (try? FileIO.rasterByteCount(width: size.width, height: size.height,
                                          stride: PixelBuffer.bytesPerPixel)) != nil else {
            throw IOError.writeFailed("scaled image exceeds the supported allocation size")
        }
        let space = profile.rgbRepresentation.cgColorSpace
        guard let source = pixels.makeCGImage(colorSpace: space) else { throw IOError.writeFailed("invalid source image") }
        var result = PixelBuffer(size: size)
        let drawn: Bool? = result.withCGContext(colorSpace: space, flipped: false) {
            $0.interpolationQuality = .high
            $0.draw(source, in: CGRect(origin: .zero, size: size.cgSize))
            return true
        }
        guard drawn == true else { throw IOError.writeFailed("could not resample the image") }
        return result
    }

    static func encode(_ buffer: PixelBuffer, profile: WorkingColorProfile, resolution: Double?,
                       format: ExportFormat, options: ExportOptions) throws -> Data {
        let type = try destinationType(format)
        let buffer = try scaled(buffer, profile: profile, scale: options.scale)
        let mode: ColorMode = profile.graySpace != nil ? .grayscale : .rgb
        let layout = RasterExportLayout(format: format, profile: profile, options: options, documentMode: mode)
        guard let image = integerImage(buffer, layout: layout),
              let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw IOError.writeFailed("could not create the \(format.displayName) encoder")
        }

        try finalize(destination, image: image, resolution: resolution, format: format, options: options)
        let profileBytes = options.embedColorProfile ? layout.exportProfile.bytes : nil
        return try RasterICCExport.exact(profileBytes, in: data as Data, container: .init(type.identifier))
    }

    static func write(_ source: any CompositeBandSource, profile: WorkingColorProfile, resolution: Double?,
                      format: ExportFormat, options: ExportOptions, documentMode: ColorMode = .rgb,
                      bitDepth: BitDepth = .eight, to url: URL) throws {
        if format.isHDR {
            if let reason = format.unavailableReason(in: documentMode) { throw IOError.unsupportedFormat(reason) }
            return try HDRRaster.write(source, profile: profile, format: format, options: options, bitDepth: bitDepth, to: url)
        }
        if documentMode == .rgb { try profile.requireRGB(.export, depth: bitDepth) }
        if profile.graySpace != nil { try profile.requireGray(.export, depth: bitDepth) }
        if options.scale != 1 {
            // Keep the shared CoreGraphics resampling path for scaled exports.
            let image = try scaled(flatten(source), profile: profile, scale: options.scale)
            var actualSize = options
            actualSize.scale = 1
            try write(BufferCompositeSource(image), profile: profile, resolution: resolution, format: format,
                      options: actualSize, documentMode: documentMode, bitDepth: bitDepth, to: url)
            return
        }

        if documentMode == .lab, format == .tiff {
            let depth = max(bitDepth.rawValue, options.sixteenBit ? 16 : 8)
            return try TIFFLab.write(source, profile: profile, resolution: resolution, depth: depth, options: options, to: url)
        }

        let layout = RasterExportLayout(format: format, profile: profile, options: options,
                                        documentMode: documentMode, bitDepth: bitDepth)
        let embedded = options.embedColorProfile ? layout.exportProfile.bytes : nil
        if format == .tiff {
            let monochrome = documentMode == .grayscale || documentMode == .bitmap
            let tiffProfile = options.embedColorProfile && monochrome && profile.graySpace == nil
                ? WorkingColorProfile.genericGray().bytes : embedded
            return try TIFFStripWriter.write(size: source.size, colors: layout.colorChannels,
                                             alpha: documentMode == .bitmap ? false : nil, depth: layout.depth,
                                             photometric: monochrome ? 1 : 2, profile: tiffProfile,
                                             resolution: resolution ?? 72, compression: options.tiffCompression, to: url) { emit in
                try layout.writePackedRows(source, emit: emit)
            }
        }
        if format == .png, options.sixteenBit {
            return try Exact16PNG.write(source, layout: layout, profile: embedded, resolution: resolution ?? 72, to: url)
        }
        let type = try destinationType(format)
        let provider = try ExportRasterProvider(source, layout: layout)
        // ImageIO requests an entire raster from a direct provider for these formats.
        // The sequential provider produces a row at a time.
        let sequential = format == .png || format == .jpeg
        guard let image = layout.image(size: source.size, provider: provider.makeProvider(sequential: sequential)) else {
            throw IOError.writeFailed("could not create the \(format.displayName) image")
        }
        try FileIO.atomically(to: url, withTemporaryURL: { file, temporary in
            let output = ExportRasterOutput(file)
            guard let consumer = output.makeConsumer(),
                  let destination = CGImageDestinationCreateWithDataConsumer(consumer, type.identifier as CFString, 1, nil)
            else { throw IOError.writeFailed("could not create the \(format.displayName) encoder") }
            let encoded = Result { try finalize(destination, image: image, resolution: resolution,
                                                format: format, options: options) }
            try provider.checkError()
            if let error = output.error { throw error }
            try encoded.get()
            if options.embedColorProfile, documentMode == .rgb || profile.graySpace != nil {
                try RasterICCExport.restore(layout.exportProfile.bytes, in: temporary, container: .init(type.identifier))
            } else if !options.embedColorProfile, format == .png {
                try RasterICCExport.restore(nil, in: temporary, container: .png)
            }
        })
    }

    private static func flatten(_ source: any CompositeBandSource) throws -> PixelBuffer {
        let size = source.size
        let (area, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        guard !size.isEmpty, !overflow, area <= Int.max / PixelBuffer.bytesPerPixel else {
            throw IOError.writeFailed("invalid export dimensions")
        }
        let pixels = try [Float16](unsafeUninitializedCapacity: area * 4) { target, initialized in
            guard let base = target.baseAddress else { return }
            var y = 0
            while y < size.height {
                try source.withBand(containing: y) { band in
                    for row in band.rows {
                        let output = base + row * size.width * 4
                        if band.format == .rgba16f {
                            output.initialize(from: band.row(row), count: size.width * 4)
                        } else {
                            for x in 0..<size.width {
                                let p = band.pixel(x: x, y: row)
                                for component in 0..<4 { (output + x * 4 + component).initialize(to: Float16(p[component])) }
                            }
                        }
                    }
                    y = band.rows.upperBound
                }
            }
            initialized = target.count
        }
        return PixelBuffer(width: size.width, height: size.height, data: pixels)
    }

    private static func destinationType(_ format: ExportFormat) throws -> UTType {
        let type: UTType = switch format {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .tiff: .tiff
        case .webp: .webP
        case .gif: .gif
        case .bmp: .bmp
        default: throw IOError.writeFailed("layered export requires a document")
        }
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        guard types.contains(type.identifier) else {
            throw IOError.unsupportedFormat("\(format.displayName) export on this version of macOS")
        }
        return type
    }

    private static func finalize(_ destination: CGImageDestination, image: CGImage, resolution: Double?,
                                 format: ExportFormat, options: ExportOptions) throws {
        var metadata: [CFString: Any] = [:]
        if let resolution, resolution.isFinite, resolution > 0 {
            metadata[kCGImagePropertyDPIWidth] = resolution
            metadata[kCGImagePropertyDPIHeight] = resolution
        }
        if format.supportsQuality {
            metadata[kCGImageDestinationLossyCompressionQuality] = options.quality.isFinite ? clamp(options.quality, 0, 1) : 0.9
        }
        CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw IOError.writeFailed("ImageIO could not encode \(format.displayName)")
        }
    }

    private static func integerImage(_ buffer: PixelBuffer, layout: RasterExportLayout) -> CGImage? {
        let count = buffer.height * layout.rowBytes(buffer.width)
        var data = Data(count: count)
        buffer.data.withUnsafeBufferPointer { pixels in
            data.withUnsafeMutableBytes { raw in
                guard let source = pixels.baseAddress, let dest = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                layout.convert(source, count: buffer.width * buffer.height, to: dest)
            }
        }
        return layout.image(size: buffer.size, provider: CGDataProvider(data: data as CFData))
    }

    static func unit(_ value: Float) -> Float { value.isNaN ? 0 : clamp(value, 0, 1) }
}


final class BufferCompositeSource: CompositeBandSource {
    private let buffer: PixelBuffer
    var size: IntSize { buffer.size }

    init(_ buffer: PixelBuffer) { self.buffer = buffer }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        let start = row / 128 * 128
        let end = min(size.height, start + 128)
        try buffer.data.withUnsafeBytes { bytes in
            let range = start * buffer.bytesPerRow..<end * buffer.bytesPerRow
            let band = UnsafeRawBufferPointer(rebasing: bytes[range])
            try consume(CompositeBand(rows: start..<end, bytesPerRow: buffer.bytesPerRow, pixels: band))
        }
    }
}
