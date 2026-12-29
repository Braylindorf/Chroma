// CONTRACT with the UI.
import ChromaCore
import Foundation
import UniformTypeIdentifiers

public enum IOError: LocalizedError, CustomStringConvertible {
    case unsupportedFormat(String)
    case corrupt(String)
    case writeFailed(String)
    /// A valid picture needs more than the largest raster Chroma handles.
    case tooLarge
    /// What was to be replaced here isn't what the person agreed to replace anymore.
    case destinationChanged(URL)
    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unsupportedFormat(let f): "Chroma doesn't support \(f)."
        case .corrupt(let why): "The file is damaged: \(why)"
        case .writeFailed(let why): "Couldn't save: \(why)"
        case .tooLarge: "The image or layer exceeds the memory limit for this format and bit depth."
        case .destinationChanged(let url): "Couldn't save: “\(url.lastPathComponent)” changed while it was being saved."
        }
    }
}

public enum ExportFormat: String, CaseIterable, Sendable, Identifiable, Codable {
    case png, jpeg, heic, tiff, webp, gif, bmp, psd, psb, chroma
    case exr, hdr, avif
    public func unavailableReason(in mode: ColorMode, exact16Reason _: String? = nil) -> String? {
        if !hasPlatformEncoder { return "\(displayName) export requires an encoder on this Mac." }
        guard mode == .cmyk else { return nil }
        switch self {
        case .chroma, .psd, .psb, .tiff, .jpeg: return nil
        default: return "\(displayName) export requires converting this CMYK document to RGB."
        }
    }
    /// The format's gate and any size limit that applies to this canvas.
    package func unavailableReason(in mode: ColorMode, size: IntSize) -> String? {
        if let reason = unavailableReason(in: mode) { return reason }
        if self == .psd, PSDSizeLimit.requiresPSB(size) { return PSDSizeLimit.dimensions.errorDescription }
        if self == .jpeg, mode == .cmyk, !CMYKJPEG.supportsSize(size) {
            return "This canvas is too large for CMYK JPEG export."
        }
        return nil
    }

    /// Check the writer's output dimensions before any slice in a batch replaces a file.
    package func validateSliceSizes(in document: Document, options: ExportOptions) throws {
        try validateBatchSizes(document.slices.map { $0.rect.size }, in: document, options: options)
    }

    package func validateBatchSizes(_ inputs: [IntSize], in document: Document, options: ExportOptions) throws {
        let sizes = try inputs.map { try ScaledExportBands.outputSize($0, scale: options.scale) }
        guard sizes.allSatisfy({ $0.width <= 300_000 && $0.height <= 300_000 }) else {
            throw IOError.writeFailed("invalid export dimensions")
        }
        if self == .tiff {
            let layout = try RasterExportLayout(format: .tiff, profile: document.colorProfile, options: options,
                                            documentMode: document.colorMode, bitDepth: document.bitDepth)
            let profile = document.colorMode == .lab ? try TIFFLab.outputProfile(options)
                : (options.embedColorProfile ? layout.exportProfile.bytes : nil)
            let metadata = PhotoMetadataIO.export(document.photoMetadata, options: options)?.xmpPacket
            let overhead = (profile?.count ?? 0) + (metadata?.count ?? 0)
            // As in the writer, allow for alpha until the pixel bands prove the image opaque.
            let channels = document.colorMode == .bitmap ? 1 : layout.colorChannels + 1
            for size in sizes {
                _ = try TIFFStripWriter.plan(size: size, channels: channels, depth: layout.depth,
                                             profileSize: overhead, compression: options.tiffCompression)
            }
        } else if self == .jpeg {
            // JPEG frame headers use 16-bit dimensions even when the encoder streams rows.
            guard sizes.allSatisfy({ $0.width <= UInt16.max && $0.height <= UInt16.max }) else {
                throw IOError.writeFailed("JPEG dimensions cannot exceed 65,535 pixels")
            }
        } else if self == .png && options.sixteenBit {
            for size in sizes { try Exact16PNG.checkSize(size) }
        }
    }

    /// Why the export dialog fixes the color metadata setting.
    package func profileReason(in mode: ColorMode) -> String? {
        if self == .chroma { return "\(displayName) always keeps the document's color profile." }
        if isHDR { return "\(displayName) stores RGB chromaticities in its header without an ICC profile." }
        if mode == .cmyk { return "CMYK files embed the working profile." }
        if isPSD, mode == .bitmap { return "Bitmap \(displayName) stores black and white without a color profile." }
        if isPSD, mode == .lab { return "Lab \(displayName) uses D50 Lab without an ICC profile." }
        return nil
    }

    /// Nil when the user can choose whether to include the profile.
    package func fixedProfileSetting(in mode: ColorMode) -> Bool? {
        guard profileReason(in: mode) != nil else { return nil }
        return !isPSD || mode == .cmyk
    }

    package func profileReason(for document: Document) -> String? {
        if isPSD, Self.keepsUntaggedPSD(document) {
            return "\(displayName) keeps this document's assumed profile unembedded."
        }
        return profileReason(in: document.colorMode)
    }

    package func fixedProfileSetting(for document: Document) -> Bool? {
        if isPSD, Self.keepsUntaggedPSD(document) { return false }
        return fixedProfileSetting(in: document.colorMode)
    }

    static func keepsUntaggedPSD(_ document: Document) -> Bool {
        if document.colorMode == .cmyk, let profile = document.cmykProfile {
            return profile.origin == .assumed && profile.intentionallyUntagged
        }
        return (document.colorMode == .rgb || document.usesGrayProfile)
            && document.colorProfile.origin == .assumed
            && (document.exact16BitEditingUnavailableReason != nil || document.colorProfile.intentionallyUntagged)
    }

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .png: "PNG"; case .jpeg: "JPEG"; case .heic: "HEIC"; case .tiff: "TIFF"; case .webp: "WebP"
        case .gif: "GIF"; case .bmp: "BMP"; case .psd: "PSD"; case .psb: "PSB"; case .chroma: "Chroma Document"
        case .exr: "OpenEXR"; case .hdr: "Radiance"; case .avif: "AVIF"
        }
    }
    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"; case .heic: "heic"; case .tiff: "tiff"; default: rawValue
        }
    }

    /// A save panel constrains the chosen name, but resolving a link can give the writer a different one.
    package func validateDestination(_ url: URL, directWriteTo original: URL? = nil) throws {
        let ext = url.pathExtension.lowercased()
        let type: ExportFormat? = switch ext {
        case "jpg", "jpe", "jfif": .jpeg
        case "tif": .tiff
        case "heif": .heic
        case "rgbe": .hdr
        default: ExportFormat(rawValue: ext)
        }
        if let original {
            // A direct scratch file can have any name, including in a linked folder. A link at the
            // file itself must identify a compatible format even if the two filenames are identical.
            if type == nil, original.lastPathComponent == url.lastPathComponent {
                let folder = original.deletingLastPathComponent().resolvingSymlinksInPath()
                if original.path == url.path || folder.path == url.deletingLastPathComponent().path { return }
            }
        }
        guard type == self else {
            throw IOError.writeFailed("“\(url.lastPathComponent)” doesn’t match \(displayName). Choose a name ending in .\(fileExtension).")
        }
    }

    /// Both versions share the layer, channel and profile rules.
    package var isPSD: Bool { self == .psd || self == .psb }

    /// Whether the format keeps layers.
    public var isLayered: Bool { isPSD || self == .chroma }
    public var supportsQuality: Bool { self == .jpeg || self == .heic || self == .webp || self == .avif }
    public var supportsTransparency: Bool { self != .jpeg && self != .bmp && self != .hdr }
    /// Whether color samples are encoded as scene-linear HDR.
    public var isHDR: Bool { self == .exr || self == .hdr }
}

/// The channel precision of an OpenEXR export.
public enum OpenEXRPrecision: String, Sendable, Equatable { case half, full }

public struct ExportOptions: Sendable, Equatable {
    /// 0…1 for lossy formats.
    public var quality: Double = 0.9
    /// Embed the document's ICC profile.
    public var embedColorProfile = true
    /// Request higher precision (16-bit PNG, TIFF and PSD or 10-bit AVIF color).
    public var sixteenBit = false
    /// Defaults to half through 16-bit documents, and full for 32-bit documents.
    public var exrPrecision: OpenEXRPrecision?
    /// Lossless strip compression used by TIFF export.
    public var tiffCompression: TIFFCompression = .defaultChoice
    /// Scale factor applied on export (1 = actual size).
    public var scale: Double = 1
    /// Intent and black point compensation for Lab file channels.
    public var labConversion = InkConversionSettings()
    /// Which descriptive photo tags the export may share.
    public var metadata: ExportMetadata = .all
    /// Include location tags with All metadata.
    public var includeLocation = false
    public init() {}
}

public enum DocumentIO {
    /// The Chroma native document type.
    public static let chromaType = UTType(exportedAs: "com.bsuite.chroma.document", conformingTo: .data)

    static let avifType = UTType(importedAs: "public.avif", conformingTo: .image)
    static let jpegXLType = UTType(importedAs: "public.jpeg-xl", conformingTo: .image)
    static let jpeg2000Type = UTType(importedAs: "public.jpeg-2000", conformingTo: .image)
    package static let psbType = UTType(importedAs: "com.adobe.photoshop-large-image", conformingTo: .image)

    /// Types the Open and Place panels accept.
    public static var readableTypes: [UTType] {
        [chromaType, .png, .jpeg, .heic, .heif, avifType, jpegXLType, jpeg2000Type, .tiff, .gif, .bmp, .webP,
         UTType(filenameExtension: "psd") ?? .image, psbType,
         UTType(importedAs: HDRRaster.exrType, conformingTo: .image),
         UTType(importedAs: HDRRaster.radianceType, conformingTo: .image), .image]
    }

    /// Opens any supported file. Layered formats (.chroma, .psd, .psb) keep layers; others become a
    /// single "Background" pixel layer. The source profile determines the document working space.
    public static func read(from url: URL) throws -> Document {
        try read(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
    }

    /// Opens a file with the designated RGB carrier and conversion policy for Lab channels.
    public static func read(from url: URL, labProfile: (BitDepth) -> WorkingColorProfile,
                            labConversion: InkConversionSettings) throws -> Document {
        try readForEditing(from: url, labProfile: labProfile, labConversion: labConversion).document
    }

    /// A recognized file may have a misleading extension. Only replace it in its original container.
    package static func readForEditing(from url: URL, labProfile: (BitDepth) -> WorkingColorProfile,
                                       labConversion: InkConversionSettings) throws -> (document: Document, canSaveInPlace: Bool) {
        try readForEditing(from: url, labProfile: labProfile, labConversion: labConversion, report: { _ in })
    }

    package static func readForEditing(from url: URL, labProfile: (BitDepth) -> WorkingColorProfile,
                                       labConversion: InkConversionSettings, report: (Set<PSDImportLoss>) -> Void)
        throws -> (document: Document, canSaveInPlace: Bool) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let signature = try file.read(upToCount: 8) ?? Data()
        let ext = url.pathExtension.lowercased()
        if ext == "chroma" || signature == NativeDocument.magic {
            return (try NativeDocument.read(Data(contentsOf: url, options: .mappedIfSafe)), ext == "chroma")
        }
        if ext == "psd" || ext == "psb" || signature.starts(with: "8BPS".utf8) {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let input = try PSDReader.readForEditing(data, largeDocument: ext == "psb", labProfile: labProfile,
                                                     labConversion: labConversion, report: report)
            return (input.document, (ext == "psd" || ext == "psb") && input.canSaveInPlace)
        }
        return (try RasterIO.read(url, labProfile: labProfile, labConversion: labConversion), false)
    }

    /// Reads placement files with their native source precision, including Lab composite channels.
    package static func readForPlacement(from url: URL, into destination: Document,
                                         settings: InkConversionSettings) throws -> Document {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if data.starts(with: NativeDocument.magic) { return try NativeDocument.read(data) }
        let transfer = LabImageTransfer(destination: destination.colorProfile, settings: settings)
        if data.starts(with: "8BPS".utf8) { return try PSDReader.read(data, labTransfer: transfer) }
        return try RasterIO.readTransferImage(data, labTransfer: transfer, fileExtension: url.pathExtension)
    }

    /// Writes the native layered format (round-trips the editable document state).
    public static func writeNative(_ document: Document, to url: URL) throws {
        try NativeDocument.write(document, to: url)
    }

    package static func writeNative(_ document: Document, workingPreview: PixelBuffer?, to url: URL) throws {
        try NativeDocument.write(document, workingPreview: workingPreview, to: url)
    }

    /// Exports the native document with the chosen metadata sharing policy.
    package static func exportNative(_ document: Document, flattened: PixelBuffer? = nil,
                                     options: ExportOptions, to url: URL) throws {
        try exportNative(document, flattened: flattened, workingPreview: nil, options: options, to: url)
    }

    package static func exportNative(_ document: Document, flattened: PixelBuffer? = nil,
                                     workingPreview: PixelBuffer?, options: ExportOptions, to url: URL) throws {
        guard options.scale == 1 else { throw IOError.writeFailed("Chroma export requires actual size") }
        var copy = document
        copy.photoMetadata = PhotoMetadataIO.export(document.photoMetadata, options: options)
        try NativeDocument.write(copy, flattened: flattened, workingPreview: workingPreview, to: url)
    }

    /// Check before compositing as well as at the writer boundary. Bitmap stores no group records.
    package static func validatePSDGroupDepth(_ document: Document) throws {
        guard document.colorMode != .bitmap else { return }
        for (layer, depth) in document.layerTree where depth >= PSDStructure.maximumGroupDepth && layer.children != nil {
            throw IOError.writeFailed("Chroma can reopen a PSD with at most \(PSDStructure.maximumGroupDepth) nested groups.")
        }
    }

    /// Writes a layered 8-bit PSD. `flattened` is the document composite.
    public static func writePSD(_ document: Document, flattened: PixelBuffer, to url: URL) throws {
        try writePSD(document, flattened: flattened, options: ExportOptions(), to: url)
    }

    /// Writes a layered PSD, optionally in 16-bit RGB and with an embedded ICC profile.
    /// Writes PSB only for a .psb destination. Larger canvases require that container.
    public static func writePSD(_ document: Document, flattened: PixelBuffer, options: ExportOptions, to url: URL) throws {
        guard options.scale == 1 else { throw IOError.writeFailed("PSD export requires actual size") }
        try PSDWriter.write(document, flattened: flattened, options: options, to: url)
    }

    /// Writes a layered PSD, reading the merged image in horizontal bands.
    public static func writePSD(_ document: Document, composite: any CompositeBandSource,
                                options: ExportOptions = ExportOptions(), to url: URL) throws {
        guard options.scale == 1 else { throw IOError.writeFailed("PSD export requires actual size") }
        try autoreleasepool {
            if let flat = composite.materializedPixels {
                try PSDWriter.write(document, flattened: flat, options: options, to: url)
            } else {
                try PSDWriter.write(document, composite: composite, options: options, to: url)
            }
        }
    }

    /// Writes a flat image format from a serial composite band source.
    public static func export(_ composite: any CompositeBandSource, colorProfile: ColorProfile, resolution: Double,
                              format: ExportFormat, options: ExportOptions, to url: URL) throws {
        try export(composite, workingProfile: WorkingColorProfile.system(colorProfile), resolution: resolution,
                   format: format, options: options, to: url)
    }

    /// Writes a composite with its exact working profile from a serial band source.
    public static func export(_ composite: any CompositeBandSource, workingProfile colorProfile: WorkingColorProfile, resolution: Double,
                              format: ExportFormat, options: ExportOptions, to url: URL) throws {
        try autoreleasepool {
            try RasterIO.write(composite, profile: colorProfile, resolution: resolution, format: format,
                               options: options, documentMode: colorProfile.graySpace == nil ? .rgb : .grayscale, to: url)
        }
    }

    /// Writes a flat image format. `flattened` comes from `Compositor.flatten`.
    public static func export(_ flattened: PixelBuffer, colorProfile: ColorProfile, resolution: Double,
                              format: ExportFormat, options: ExportOptions, to url: URL) throws {
        try export(flattened, workingProfile: WorkingColorProfile.system(colorProfile), resolution: resolution,
                   format: format, options: options, to: url)
    }

    /// Writes a flattened image with its exact working profile.
    public static func export(_ flattened: PixelBuffer, workingProfile colorProfile: WorkingColorProfile, resolution: Double,
                              format: ExportFormat, options: ExportOptions, to url: URL) throws {
        try export(BufferCompositeSource(flattened), workingProfile: colorProfile, resolution: resolution,
                   format: format, options: options, to: url)
    }

    /// Writes native inks without materializing an RGB composite or re-separating any plates.
    public static func exportInks(_ document: Document, format: ExportFormat, options: ExportOptions, to url: URL) throws {
        guard document.colorMode == .cmyk else { throw CMYKDocumentError.mixedStorage }
        if let reason = format.unavailableReason(in: document.colorMode) { throw IOError.unsupportedFormat(reason) }
        guard options.scale == 1 else { throw IOError.writeFailed("CMYK export requires actual size") }
        guard options.embedColorProfile || (format.isPSD && ExportFormat.keepsUntaggedPSD(document)) else {
            throw IOError.writeFailed("CMYK export requires its working profile")
        }
        switch format {
        case .chroma: try exportNative(document, options: options, to: url)
        case .psd, .psb:
            try format.validateDestination(url, directWriteTo: format == .psd ? url : nil)
            try PSDWriter.writeCMYK(document, options: options, to: url)
        case .tiff: try CMYKTIFF.write(document, options: options, url: url)
        case .jpeg: try CMYKJPEG.write(document, options: options, to: url)
        default: throw IOError.unsupportedFormat("native CMYK in this file format")
        }
    }

    /// Exports a document through the appropriate layered or raster writer.
    public static func export(document: Document, flattened: PixelBuffer, format: ExportFormat,
                              options: ExportOptions, to url: URL) throws {
        if document.colorMode == .cmyk { return try exportInks(document, format: format, options: options, to: url) }
        switch format {
        case .chroma:
            try exportNative(document, flattened: flattened, options: options, to: url)
        case .psd, .psb:
            try format.validateDestination(url, directWriteTo: format == .psd ? url : nil)
            try writePSD(document, flattened: flattened, options: options, to: url)
        default:
            try export(document: document, composite: BufferCompositeSource(flattened), format: format, options: options, to: url)
        }
    }

    /// Exports a document's composite, preserving its native mode and depth where the format supports them.
    public static func export(document: Document, composite: any CompositeBandSource, format: ExportFormat,
                              options: ExportOptions, to url: URL) throws {
        if document.colorMode == .cmyk { return try exportInks(document, format: format, options: options, to: url) }
        if canExportExact16Rows(document, format: format, options: options) {
            return try exportExact16(document, format: format, options: options, to: url)
        }
        switch format {
        case .chroma:
            try exportNative(document, options: options, to: url)
        case .psd, .psb:
            try format.validateDestination(url, directWriteTo: format == .psd ? url : nil)
            try writePSD(document, composite: composite, options: options, to: url)
        default:
            try RasterIO.write(composite, profile: document.colorProfile, resolution: document.resolution,
                               format: format, options: options, documentMode: document.colorMode,
                               bitDepth: document.bitDepth, photoMetadata: document.photoMetadata, to: url)
        }
    }

    /// Decodes PNG or TIFF into a buffer in a named working space.
    public static func decodeImage(data: Data, colorProfile: ColorProfile) -> PixelBuffer? {
        decodeImage(data: data, workingProfile: .system(colorProfile))
    }

    /// Decodes a flat image into a buffer in the requested working space.
    public static func decodeImage(data: Data, workingProfile: WorkingColorProfile) -> PixelBuffer? {
        RasterIO.decode(data, profile: workingProfile)
    }

    /// PNG data for the pasteboard (for Copy).
    public static func encodePNG(_ buffer: PixelBuffer, colorProfile: ColorProfile) -> Data? {
        encodePNG(buffer, workingProfile: .system(colorProfile))
    }

    /// Encodes pasteboard samples with the document's exact working profile.
    public static func encodePNG(_ buffer: PixelBuffer, workingProfile: WorkingColorProfile) -> Data? {
        try? RasterIO.encode(buffer, profile: workingProfile, resolution: nil, format: .png, options: ExportOptions())
    }
}
