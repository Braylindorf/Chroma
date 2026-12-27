import ChromaCore
import Foundation

extension DocumentIO {
    /// The structural eligibility shared by export controls, dispatch and the raw row writer.
    package static func exact16FlatExportReason(_ document: Document) -> String? {
        guard exact16FlatRaster(document) != nil else {
            return "Exact 16-bit flat export needs one visible Normal pixel layer without a mask, effects or reduced opacity."
        }
        return nil
    }

    /// Returns the one native source when no compositing is needed.
    package static func exact16FlatRaster(_ document: Document) -> RasterContent? {
        guard document.bitDepth == .sixteen,
              let raster = directWorkingRaster(document), raster.surface.format == .rgba16u else { return nil }
        return raster
    }

    /// A visible, uncomposited raster whose samples use the document's additive profile.
    package static func directWorkingRaster(_ document: Document) -> RasterContent? {
        guard (document.colorMode == .rgb || document.colorMode == .grayscale),
              (document.colorProfile.graySpace == nil || document.colorMode == .grayscale),
              document.layers.count == 1, let layer = document.layers.first, layer.kind == .pixels,
              layer.isVisible, layer.opacity == 1, layer.fillOpacity == 1, layer.blendMode == .normal, layer.knockout == .none,
              !layer.isClippingMask, layer.mask == nil, layer.vectorMask?.affectsCoverage != true, layer.style == nil,
              let raster = layer.raster else { return nil }
        return raster
    }

    /// True when the writer can preserve native words, including transparent color.
    package static func canExportExact16Rows(_ document: Document, format: ExportFormat, options: ExportOptions) -> Bool {
        (format == .tiff || (format == .png && options.sixteenBit))
            && options.scale == 1 && !document.size.isEmpty
            && document.size.width <= 100_000 && document.size.height <= 100_000
            && (format == .tiff || (try? FileIO.rasterByteCount(width: document.size.width, height: document.size.height, stride: 8)) != nil)
            && exact16FlatRaster(document) != nil
    }

    /// Writes native device rows without a display composite or a color conversion.
    package static func exportExact16(_ document: Document, format: ExportFormat, options: ExportOptions, to url: URL) throws {
        if let reason = exact16FlatExportReason(document) { throw IOError.unsupportedFormat(reason) }
        guard canExportExact16Rows(document, format: format, options: options), let raster = exact16FlatRaster(document) else {
            throw IOError.writeFailed("exact row export requires actual-size 16-bit PNG or TIFF")
        }
        let gray = document.colorMode == .grayscale
        let outputProfile = gray && document.colorProfile.graySpace == nil ? WorkingColorProfile.genericGray() : document.colorProfile
        let profile = options.embedColorProfile ? outputProfile.bytes : nil
        let xmpPacket = PhotoMetadataIO.export(document.photoMetadata, options: options)?.xmpPacket
        switch format {
        case .png:
            try FileIO.atomically(to: url, format: .png) { output in
                try Exact16PNG.write(raster, size: document.size, gray: gray, profile: profile,
                                     resolution: document.resolution, xmpPacket: xmpPacket) {
                    try output.write(contentsOf: $0)
                }
            }
        case .tiff:
            let alpha = try !Exact16Rows.isOpaque(raster, size: document.size)
            try TIFFStripWriter.write(size: document.size, colors: gray ? 1 : 3, alpha: alpha, depth: 16,
                                      photometric: gray ? 1 : 2, profile: profile, resolution: document.resolution,
                                      compression: options.tiffCompression, xmpPacket: xmpPacket, to: url) { emit in
                try Exact16Rows.encode(raster, size: document.size, gray: gray, littleEndian: false, alpha: alpha) {
                    try emit($0, !alpha)
                }
            }
        default:
            throw IOError.unsupportedFormat("these exact 16-bit rows in \(format.displayName)")
        }
    }

    /// Exports exact composite samples for a document or an already cropped region.
    package static func exportExact16Composite(_ composite: any CompositeBandSource, document: Document,
                                              format: ExportFormat, options: ExportOptions, to url: URL) throws {
        if let reason = format.unavailableReason(in: document.colorMode) { throw IOError.unsupportedFormat(reason) }
        try RasterIO.write(composite, profile: document.colorProfile, resolution: document.resolution, format: format,
                           options: options, documentMode: document.colorMode, bitDepth: document.bitDepth,
                           photoMetadata: document.photoMetadata, to: url)
    }

    package static func encodeExact16Clipboard(_ raster: RasterContent, size: IntSize,
                                                mode: ColorMode, profile: WorkingColorProfile) throws -> Data {
        guard raster.surface.format == .rgba16u, !size.isEmpty, size.width <= 100_000, size.height <= 100_000,
              mode == .rgb || mode == .grayscale || mode == .lab,
              (profile.graySpace != nil) == (mode == .grayscale) else {
            throw IOError.unsupportedFormat("this exact 16-bit clipboard layout")
        }
        var data = Data()
        try Exact16PNG.write(raster, size: size, gray: mode == .grayscale, profile: profile.bytes, resolution: 72,
                             clipboard: true) {
            data.append($0)
        }
        return data
    }

    package static func decodeExact16Clipboard(_ data: Data) throws -> Document? {
        try Exact16PNG.read(data)
    }

    /// Reads a PNG or TIFF clipboard image with the full precision provided by its decoder.
    package static func decodeExternalClipboardImage(_ data: Data, into destination: Document? = nil,
                                                      settings: InkConversionSettings = .init()) throws -> Document {
        try RasterIO.readTransferImage(data, labTransfer: destination.map {
            LabImageTransfer(destination: $0.colorProfile, settings: settings)
        })
    }
}
