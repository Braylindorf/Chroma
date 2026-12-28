import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum RasterIO {
    /// Tests can lower the destination limit to exercise the real decoders with small images.
    @TaskLocal static var maximumRasterBytes = FileIO.maximumRasterBytes

    static var sourceOptions: CFDictionary { [kCGImageSourceShouldAllowFloat: true] as CFDictionary }

    static func read(_ url: URL, labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                     labConversion: InkConversionSettings = .init()) throws -> Document {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if let hdr = try HDRRaster.read(data, extension: url.pathExtension.lowercased()) { return hdr }
        let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions)
        if let page = try firstTIFFPage(in: data, source: source) {
            return try readTIFF(data, page: page, labProfile: labProfile, labConversion: labConversion)
        }
        let exact = try exactRows(data)
        if exact == nil, let normalized = try APNGFrames.withPosterFrame(data),
           let source = CGImageSourceCreateWithData(normalized as CFData, sourceOptions) {
            return try readPage(source, data: normalized, index: 1, labProfile: labProfile, labConversion: labConversion)
        }
        if var direct = exact {
            direct.photoMetadata = source.flatMap { PhotoMetadataIO.read($0) }
            return direct
        }
        guard let source, CGImageSourceGetType(source) != nil else {
            throw IOError.unsupportedFormat(url.pathExtension)
        }
        var document = try read(source, data: data, labProfile: labProfile, labConversion: labConversion)
        document.photoMetadata = PhotoMetadataIO.read(source)
        return document
    }

    /// The first page when it needs its own reader: other directories come before or after it.
    private static func firstTIFFPage(in data: Data, source: CGImageSource?) throws -> TIFFDirectory? {
        guard Exact16TIFF.recognizes(data),
              let page = try TIFFDirectory.pages(in: data, type: source.flatMap(CGImageSourceGetType))?.first else { return nil }
        let original = RasterICC.number(data, page.width == 4 ? 4 : 8, page.width, little: page.little)
        return page.offset == original && page.next(in: data) == 0 ? nil : page
    }

    private static func exactRows(_ data: Data, page: TIFFDirectory? = nil) throws -> Document? {
        // ImageIO also accepts some files outside the strict row decoders' layout and validation rules. It fills
        // damaged TIFF blocks with blank pixels, so those fail here instead.
        do {
            return try Exact16PNG.read(data) ?? Exact16TIFF.read(data, page: page)
        } catch let damage as Exact16TIFF.DamagedBlock {
            throw damage.reason
        } catch is CancellationError {
            // A cancelled row read must not restart as a full ImageIO decode.
            throw CancellationError()
        } catch {
            return nil
        }
    }

    static func readTransferImage(_ data: Data, labTransfer: LabImageTransfer? = nil,
                                  fileExtension: String? = nil) throws -> Document {
        if let hdr = try HDRRaster.read(data) { return hdr }
        let source = CGImageSourceCreateWithData(data as CFData, sourceOptions)
        if let page = try firstTIFFPage(in: data, source: source) {
            return try readTIFF(data, page: page, labTransfer: labTransfer, forPlacement: true)
        }
        if let exact = try exactRows(data) { return exact }
        if let normalized = try APNGFrames.withPosterFrame(data),
           let source = CGImageSourceCreateWithData(normalized as CFData, sourceOptions) {
            return try read(source, data: normalized, preserveClipboardPrecision: true, index: 1)
        }
        guard let source, CGImageSourceGetType(source) != nil else {
            if let fileExtension { throw IOError.unsupportedFormat(fileExtension) }
            throw IOError.corrupt("ImageIO could not read the clipboard image")
        }
        return try readTransfer(source, data: data, labTransfer: labTransfer)
    }

    private static func readTransfer(_ source: CGImageSource, data: Data, page: TIFFDirectory? = nil,
                                     labTransfer: LabImageTransfer?) throws -> Document {
        if let labTransfer, RasterICC.Container(CGImageSourceGetType(source).map { $0 as String } ?? "") == .tiff {
            let (image, properties) = try image(from: source)
            if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let photometric = tiff[kCGImagePropertyTIFFPhotometricInterpretation] as? Int, [8, 9].contains(photometric) {
                return try labTransfer.decodedTIFF(image, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                                                   photometric: photometric)
            }
            return try read(source, data: data, decodedImage: (image, properties), preserveClipboardPrecision: true, page: page)
        }
        return try read(source, data: data, preserveClipboardPrecision: true, page: page)
    }

    static func readTIFF(_ data: Data, page: TIFFDirectory, labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                         labConversion: InkConversionSettings = .init(), labTransfer: LabImageTransfer? = nil,
                         forPlacement: Bool = false) throws -> Document {
        let exact = try exactRows(data, page: page)
        if forPlacement, let exact { return exact }
        guard let source = page.source(in: data, options: sourceOptions) else {
            throw IOError.corrupt("ImageIO could not read the TIFF page")
        }
        if forPlacement { return try readTransfer(source, data: data, page: page, labTransfer: labTransfer) }
        var document = try exact ?? read(source, data: data, page: page, labProfile: labProfile, labConversion: labConversion)
        document.photoMetadata = PhotoMetadataIO.read(source)
        return document
    }

    static func readPage(_ source: CGImageSource, data: Data, index: Int, itemID: Int? = nil,
                         labProfile: (BitDepth) -> WorkingColorProfile,
                         labConversion: InkConversionSettings) throws -> Document {
        var document = try read(source, data: data, index: index, itemID: itemID, labProfile: labProfile, labConversion: labConversion)
        document.photoMetadata = PhotoMetadataIO.read(source, index: index)
        return document
    }

    private static func read(_ source: CGImageSource, data: Data,
                             decodedImage: (CGImage, [CFString: Any])? = nil, preserveClipboardPrecision: Bool = false,
                             index: Int? = nil, page: TIFFDirectory? = nil, itemID: Int? = nil,
                             labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                             labConversion: InkConversionSettings = .init()) throws -> Document {
        let type = CGImageSourceGetType(source).map { $0 as String } ?? ""
        let container = RasterICC.Container(type)
        if container == .tiff, let lab = try TIFFLab.read(data, profile: labProfile, settings: labConversion, page: page) {
            return lab
        }
        let jpeg = container == .jpeg ? try RasterICC.jpegProfile(in: data) : nil
        if let jpeg, jpeg.components == 4 { return try CMYKJPEG.read(data, header: jpeg, source: source) }
        let useDecoderProfile = container == .heif && itemID == nil && type != "public.heics"
            && index.map { $0 != CGImageSourceGetPrimaryImageIndex(source) } == true
        let hasAlternateColorTags = container == .png || (container == .heif && !useDecoderProfile)
        var colorTag = hasAlternateColorTags ? try RasterColorTag.read(data, container: container, itemID: itemID) : nil
        if case .hdr(let hdr) = colorTag {
            if let document = try readHDR(hdr, from: source, index: index) { return document }
            colorTag = try RasterColorTag.read(data, container: container, recognizeHDR: false, itemID: itemID)
        }
        let (image, properties) = try decodedImage ?? (
            container == .bitmap ? bitmapImage(from: source, data: data) : image(from: source, index: index)
        )
        if image.colorSpace?.model == .cmyk || properties[kCGImagePropertyColorModel] as? String == "CMYK" {
            guard image.colorSpace?.model == .cmyk, CGImageSourceGetType(source) == UTType.tiff.identifier as CFString else {
                throw IOError.unsupportedFormat("native CMYK in this file format")
            }
            let icc = try TIFFProfile.read(data, page: page)
            return try CMYKTIFF.read(image, icc: icc, properties: properties)
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        // ImageIO may expand packed bilevel TIFF data into 8-bit Gray, including with an ICC tag.
        let bilevelTIFF = container == .tiff && (page ?? (try? TIFFDirectory(data)))?.short(258, in: data) == 1
        let pngGray = container == .png && data.count > 25 && [0, 4].contains(data[25])
        let tiffGray = container == .tiff
            && (tiff?[kCGImagePropertyTIFFPhotometricInterpretation] as? Int).map { $0 == 0 || $0 == 1 } == true
        let jpegGray = jpeg?.components == 1
        let monochrome = image.colorSpace?.model == .monochrome || pngGray || tiffGray || jpegGray
        let mode: ColorMode = switch (monochrome, image.colorSpace?.model) {
        case (true, _):
            !preserveClipboardPrecision && (image.bitsPerComponent == 1 || bilevelTIFF)
                ? .bitmap : .grayscale
        case (_, .lab): throw IOError.unsupportedFormat("Lab samples without a supported TIFF encoding")
        default: .rgb
        }
        let jpeg2000 = container == .jpeg2000 ? try JPEG2000Header(data) : nil
        let declaredDepth = max(jpeg2000?.depth ?? 0, properties[kCGImagePropertyDepth] as? Int ?? 0)
        let depth = max(image.bitsPerComponent, declaredDepth)
        let floating = image.bitmapInfo.contains(.floatComponents)
        if (container == .jpegXL || container == .jpeg2000), image.bitsPerComponent < declaredDepth {
            let format = container == .jpegXL ? "JPEG XL" : "JPEG 2000"
            throw IOError.unsupportedFormat("\(format) at this sample precision with the macOS decoder")
        }
        let sourceDepth: BitDepth = depth > 16 || floating ? .thirtyTwo : (depth > 8 ? .sixteen : .eight)
        let bitDepth: BitDepth = mode == .bitmap ? .one : mode.clampedDepth(sourceDepth)
        let format = mode.pixelFormat(for: bitDepth)
        let size = ImageTiles.orientedSize(width: image.width, height: image.height, orientation: orientation)
        let profile: WorkingColorProfile
        if mode == .rgb || (mode == .grayscale && bitDepth != .thirtyTwo) {
            let gray = mode == .grayscale
            let bytes: Data?
            if useDecoderProfile {
                // ImageIO attaches the secondary image's decoded color space independently of the primary item.
                bytes = image.colorSpace?.copyICCData() as Data?
            } else if hasAlternateColorTags {
                bytes = try colorTag?.bytes(gray: gray)
            } else {
                bytes = try jpeg?.bytes ?? (jpeg == nil
                    ? profileBytes(in: image, data: data, container: container, jpeg2000: jpeg2000, page: page) : nil)
            }
            profile = try fileProfile(bytes, gray: gray, container: container, properties: properties, depth: bitDepth)
        } else {
            profile = .system(workingProfile(image.colorSpace, label: properties[kCGImagePropertyProfileName] as? String))
        }
        let working = profile.cgColorSpace
        let space = bitDepth == .thirtyTwo ? CGColorSpaceCreateExtended(working) ?? working : working
        let decoded = mode == .rgb ? try preservingTag(image, colorSpace: space) : image
        let surface: TiledSurface
        let planarAlpha = format == .rgba16u && container == .tiff && image.bitsPerComponent == 16
            ? try Planar16TIFF.alpha(in: data, size: IntSize(width: image.width, height: image.height), gray: monochrome, page: page)
            : nil
        if format == .rgba16u, !preserveClipboardPrecision || planarAlpha != nil {
            if let direct = try ImageTiles.decodedSamples(image, size: size, orientation: orientation, format: format,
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
            if let direct = try ImageTiles.decodedSamples(decoded, size: size, orientation: orientation, format: format,
                                                         preserveClipboardPrecision: true) {
                surface = direct
            } else if mode == .rgb {
                // ColorSync's Float32 context also covers indexed and expanded representations.
                surface = try ImageTiles.decode(decoded, orientation: orientation, format: .rgba32f, colorSpace: space)
            } else {
                throw IOError.corrupt("ImageIO did not expose the grayscale device samples")
            }
        } else if container == .tiff, mode != .bitmap,
                  let direct = try ImageTiles.decodedSamples(decoded, size: size, orientation: orientation, format: format) {
            surface = direct
        } else if profile.graySpace != nil {
            guard let gray = try ImageTiles.decodedSamples(image, size: size, orientation: orientation, format: format),
                  image.colorSpace?.model == .monochrome else {
                throw IOError.corrupt("ImageIO did not expose the grayscale device samples")
            }
            surface = gray
        } else {
            surface = try ImageTiles.decode(decoded, orientation: orientation, format: format, colorSpace: space)
        }
        var background = Layer(name: "Background", content: .pixels(RasterContent(surface: surface)))
        background.locks = [.position]
        var document = Document(size: size, resolution: try jpeg2000?.resolution(in: data) ?? resolution(properties),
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
                try checkStorage(input.size, bytesPerPixel: PixelBuffer.bytesPerPixel, tiled: false)
                return try profile.convertIncomingGray(raster.read(documentRect: input.bounds), from: input.colorProfile)
            }
            let container = RasterICC.Container(CGImageSourceGetType(source).map { $0 as String } ?? "")
            let hasAlternateColorTags = container == .png || container == .heif
            var tag = hasAlternateColorTags ? try? RasterColorTag.read(data, container: container) : nil
            if case .hdr(let hdr) = tag {
                if let input = try readHDR(hdr, from: source) {
                    guard let raster = input.activeLayer?.raster else { return nil }
                    let converted = try raster.transferring(from: input.colorProfile, to: profile, format: .rgba32f,
                                                           settings: .init())
                    return converted.read(documentRect: input.bounds)
                }
                tag = nil
            }
            let (image, properties) = try image(from: source)
            guard image.colorSpace?.model == .rgb || image.colorSpace?.model == .indexed else {
                return try decode(image, properties: properties, profile: profile)
            }
            let bytes = container == .jpegXL ? image.colorSpace?.copyICCData() as Data?
                : try (tag ?? RasterColorTag.read(data, container: container, recognizeHDR: false))?.bytes(gray: false)
            let original = try fileProfile(bytes, gray: false, container: container, properties: properties)
            return try decode(preservingTag(image, colorSpace: original.cgColorSpace), properties: properties, profile: profile)
        }()
    }

    private static func profileBytes(in image: CGImage, data: Data, container: RasterICC.Container,
                                     jpeg2000: JPEG2000Header?, page: TIFFDirectory?) throws -> Data? {
        // JPEG XL's characterization is coded into the compressed stream. The decoder's
        // color space characterizes the samples it actually returned, including decoded XYB.
        if container == .jpegXL { return image.colorSpace?.copyICCData() as Data? }
        if let jpeg2000 { return try jpeg2000.profile(in: data) }
        if let page { return try TIFFRGBProfile.entry(in: data, page: page).map { data.subdata(in: $0.payload) } }
        return try RasterICC.read(data, container: container)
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

    private static func readHDR(_ hdr: CodedHDRRaster, from source: CGImageSource, index: Int? = nil) throws -> Document? {
        let options = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR,
                       kCGImageSourceShouldAllowFloat: true,
                       kCGImageSourceGenerateImageSpecificLumaScaling: false] as CFDictionary
        let (image, properties) = try image(from: source, index: index, options: options)
        guard let depth = properties[kCGImagePropertyDepth] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return try hdr.document(from: image, depth: depth, orientation: orientation, resolution: resolution(properties))
    }

    static func resolution(_ properties: [CFString: Any]) -> Double {
        let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? properties[kCGImagePropertyDPIHeight] as? Double
        return dpi.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 72
    }

    private static func bitmapImage(from source: CGImageSource, data: Data) throws -> (CGImage, [CFString: Any]) {
        guard try RasterICC.bitmapProfile(in: data) != nil else { return try image(from: source) }
        // Decode the device samples with an sRGB header. ImageIO can refuse a BMP
        // with an embedded profile. The ordinary RGB path retags the resulting samples.
        var untagged = data
        untagged.replaceSubrange(70..<74, with: [0x42, 0x47, 0x52, 0x73])
        untagged.resetBytes(in: 126..<134)
        guard let decoder = CGImageSourceCreateWithData(untagged as CFData, sourceOptions) else {
            throw IOError.corrupt("ImageIO could not read the BMP pixels")
        }
        return try image(from: decoder)
    }

    /// Count whole tiles at the edges of a surface. A contiguous working buffer needs only its pixel rows.
    static func checkStorage(_ size: IntSize, bytesPerPixel: Int, tiled: Bool = true) throws {
        guard !size.isEmpty else { throw IOError.corrupt("invalid raster dimensions") }
        let side = tiled ? Tile.size : 1
        let columns = (size.width - 1) / side + 1
        let rows = (size.height - 1) / side + 1
        let bytes = try FileIO.rasterByteCount(width: columns, height: rows, stride: side * side * bytesPerPixel)
        guard bytes <= maximumRasterBytes else { throw IOError.tooLarge }
    }

    /// Keep the deep source's pixel budget for native floating-point and coded HDR images.
    /// Their Float32 tiles use 16 bytes per pixel. Count padded edges and keep the ordinary
    /// limit for bitmap contexts and lower-depth images promoted for Place.
    /// Returns whether the ordinary one-buffer limit would be exceeded.
    @discardableResult
    static func checkFloatImport(_ size: IntSize) throws -> Bool {
        guard !size.isEmpty else { throw IOError.corrupt("invalid raster dimensions") }
        let columns = (size.width - 1) / Tile.size + 1, rows = (size.height - 1) / Tile.size + 1
        let limit = min(maximumRasterBytes, FileIO.maximumRasterBytes)
        let tileBytes = Tile.size * Tile.size * PixelFormat.rgba32f.bytesPerPixel
        guard columns <= 2 * limit / tileBytes / rows else { throw IOError.tooLarge }
        return columns * rows * tileBytes > limit
    }

    /// Estimate from metadata before decoding. The tile decoder checks the actual format, including promotions for Place.
    static func checkSize(width: Int, height: Int, depth: Int?) throws {
        let format = depth.map { $0 <= 8 } == true ? ChromaCore.PixelFormat.rgba8 : .rgba16f
        _ = try FileIO.rasterByteCount(width: width, height: height, stride: format.bytesPerPixel)
    }

    static func image(from source: CGImageSource, index: Int? = nil, options: CFDictionary? = nil) throws -> (CGImage, [CFString: Any]) {
        let index = index ?? CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        if let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            try checkSize(width: width, height: height, depth: properties[kCGImagePropertyDepth] as? Int)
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
        try checkStorage(IntSize(width: image.width, height: image.height), bytesPerPixel: PixelBuffer.bytesPerPixel, tiled: false)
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

    static func encode(_ buffer: PixelBuffer, profile: WorkingColorProfile, resolution: Double?,
                       format: ExportFormat, options: ExportOptions) throws -> Data {
        let type = try destinationType(format)
        let source = try ScaledExportBands.source(BufferCompositeSource(buffer), scale: options.scale)
        let mode: ColorMode = profile.graySpace != nil ? .grayscale : .rgb
        let layout = try RasterExportLayout(format: format, profile: profile, options: options, documentMode: mode)
        let provider = try ExportRasterProvider(source, layout: layout)
        guard let image = layout.image(size: source.size, provider: provider.makeProvider(sequential: format == .png || format == .jpeg)),
              let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw IOError.writeFailed("could not create the \(format.displayName) encoder")
        }

        let encoded = Result { try finalize(destination, image: image, resolution: resolution, format: format, options: options) }
        try provider.checkError()
        try encoded.get()
        let profileBytes = options.embedColorProfile ? layout.exportProfile.bytes : nil
        return try RasterICCExport.exact(profileBytes, in: data as Data, container: .init(type.identifier))
    }

    static func write(_ input: any CompositeBandSource, profile: WorkingColorProfile, resolution: Double?,
                      format: ExportFormat, options: ExportOptions, documentMode: ColorMode = .rgb,
                      bitDepth: BitDepth = .eight, photoMetadata: PhotoMetadata? = nil, to url: URL) throws {
        try Task.checkCancellation()
        let source = try ScaledExportBands.source(input, scale: options.scale)
        if format.isHDR {
            if let reason = format.unavailableReason(in: documentMode) { throw IOError.unsupportedFormat(reason) }
            return try HDRRaster.write(source, profile: profile, format: format, options: options, bitDepth: bitDepth, to: url)
        }
        if documentMode == .rgb { try profile.requireRGB(.export, depth: bitDepth) }
        if profile.graySpace != nil { try profile.requireGray(.export, depth: bitDepth) }
        if documentMode == .lab, format == .tiff {
            let depth = max(bitDepth.rawValue, options.sixteenBit ? 16 : 8)
            return try TIFFLab.write(source, profile: profile, resolution: resolution, depth: depth, options: options,
                                     xmpPacket: PhotoMetadataIO.export(photoMetadata, options: options)?.xmpPacket, to: url)
        }

        let layout = try RasterExportLayout(format: format, profile: profile, options: options,
                                        documentMode: documentMode, bitDepth: bitDepth)
        let embedded = options.embedColorProfile ? layout.exportProfile.bytes : nil
        if format == .tiff {
            let monochrome = documentMode == .grayscale || documentMode == .bitmap
            return try TIFFStripWriter.write(size: source.size, colors: layout.colorChannels,
                                             alpha: documentMode == .bitmap ? false : nil, depth: layout.depth,
                                             photometric: monochrome ? 1 : 2, profile: embedded,
                                             resolution: resolution ?? 72, compression: options.tiffCompression,
                                             xmpPacket: PhotoMetadataIO.export(photoMetadata, options: options)?.xmpPacket,
                                             to: url) { emit in
                try layout.writePackedRows(source, emit: emit)
            }
        }
        if format == .png, options.sixteenBit {
            return try Exact16PNG.write(source, layout: layout, profile: embedded, resolution: resolution ?? 72,
                                        xmpPacket: PhotoMetadataIO.export(photoMetadata, options: options)?.xmpPacket, to: url)
        }
        try writeImageIO(source, layout: layout, embedded: embedded, resolution: resolution,
                         format: format, options: options, photoMetadata: photoMetadata, to: url)
    }

    static func writeImageIO(_ source: any CompositeBandSource, layout: RasterExportLayout, embedded: Data?,
                             resolution: Double?, format: ExportFormat, options: ExportOptions,
                             photoMetadata: PhotoMetadata?, to url: URL) throws {
        try Task.checkCancellation()
        let type = try destinationType(format)
        let provider = try ExportRasterProvider(source, layout: layout)
        // ImageIO requests an entire raster from a direct provider for these formats.
        // The sequential provider produces a row at a time.
        let sequential = format == .png || format == .jpeg
        guard let image = layout.image(size: source.size, provider: provider.makeProvider(sequential: sequential)) else {
            throw IOError.writeFailed("could not create the \(format.displayName) image")
        }
        try FileIO.atomically(to: url, format: format, withTemporaryURL: { file, temporary in
            let output = ExportRasterOutput(file)
            guard let consumer = output.makeConsumer(),
                  let destination = CGImageDestinationCreateWithDataConsumer(consumer, type.identifier as CFString, 1, nil)
            else { throw IOError.writeFailed("could not create the \(format.displayName) encoder") }
            let encoded = Result { try finalize(destination, image: image, resolution: resolution,
                                                format: format, options: options, photoMetadata: photoMetadata) }
            try provider.checkError()
            if let error = output.error { throw error }
            try encoded.get()
            try Task.checkCancellation()
            try RasterICCExport.restore(embedded, in: temporary, container: .init(type.identifier))
            try Task.checkCancellation()
        })
    }

    private static func destinationType(_ format: ExportFormat) throws -> UTType {
        guard let type = format.imageIODestinationType else {
            throw IOError.writeFailed("layered export requires a document")
        }
        guard ImageIOEncoders.identifiers.contains(type.identifier) else {
            throw IOError.unsupportedFormat("\(format.displayName) export on this version of macOS")
        }
        return type
    }

    private static func finalize(_ destination: CGImageDestination, image: CGImage, resolution: Double?,
                                 format: ExportFormat, options: ExportOptions, photoMetadata: PhotoMetadata? = nil) throws {
        // Clipboard and native previews use the PNG encoder without file metadata.
        var metadata: [CFString: Any] = [:]
        if resolution != nil { metadata[kCGImagePropertyOrientation] = 1 }
        if let resolution, resolution.isFinite, resolution > 0 {
            metadata[kCGImagePropertyDPIWidth] = resolution
            metadata[kCGImagePropertyDPIHeight] = resolution
        }
        if format.supportsQuality {
            let quality = options.quality.isFinite ? clamp(options.quality, 0, 1) : 0.9
            // ImageIO rejects AVIF at exactly 1.0. Keep the top of the slider in its lossy range.
            metadata[kCGImageDestinationLossyCompressionQuality] = format == .avif ? min(quality, 0.9999) : quality
        }
        if format.metadataUnavailableReason == nil, let photoMetadata,
           let tags = PhotoMetadataIO.exportTags(photoMetadata, options: options) {
            metadata[kCGImageMetadataShouldExcludeGPS] = options.metadata != .all || !options.includeLocation
            CGImageDestinationAddImageAndMetadata(destination, image, tags, metadata as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw IOError.writeFailed("ImageIO could not encode \(format.displayName)")
        }
    }

    static func unit(_ value: Float) -> Float { value.isNaN ? 0 : clamp(value, 0, 1) }
}


private enum ImageIOEncoders {
    static let identifiers = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
}

extension ExportFormat {
    package var imageIODestinationType: UTType? {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .avif: DocumentIO.avifType
        case .tiff: .tiff
        case .webp: .webP
        case .gif: .gif
        case .bmp: .bmp
        case .psd, .psb, .chroma, .exr, .hdr: nil
        }
    }

    /// Formats whose availability varies with the set of installed ImageIO encoders.
    package var hasPlatformEncoder: Bool {
        guard self == .avif || self == .webp, let type = imageIODestinationType else { return true }
        return ImageIOEncoders.identifiers.contains(type.identifier)
    }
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
