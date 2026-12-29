import ChromaCore
import CoreGraphics
import Foundation
import ImageIO

/// A metadata-only inventory of the displayed pictures in an image file.
package struct RasterPages: Sendable {
    package struct Page: Identifiable, Sendable {
        package let id: Int
        package let size: IntSize
        package let duration: Double?
        fileprivate let sourceIndex: Int
        fileprivate var itemID: Int? = nil
    }

    static let maximumCount = 4_096
    package let url: URL
    package let pages: [Page]
    package let isAnimated: Bool
    /// Estimated storage depth of the first picture, which every layer takes.
    private let depth: Int
    private let data: Data
    private let tiffPages: [TIFFDirectory]

    package func name(for index: Int) -> String { "\(isAnimated ? "Frame" : "Page") \(index + 1)" }

    /// The pictures of a file with more than one. Nil for every other file.
    package static func inspect(_ url: URL) throws -> Self? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 12) ?? Data()
        guard Exact16TIFF.recognizes(header) || header.starts(with: Exact16PNG.signature)
                || header.starts(with: "GIF87a".utf8) || header.starts(with: "GIF89a".utf8)
                || RasterICC.tag(header, 8, "WEBP") || RasterICC.tag(header, 4, "ftyp") else { return nil }

        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, RasterIO.sourceOptions),
              let type = CGImageSourceGetType(source) else { return nil }
        if Exact16TIFF.recognizes(data) {
            guard let directories = try TIFFDirectory.pages(in: data, type: type), directories.count > 1 else { return nil }
            let pages = try directories.enumerated().map { index, directory in
                let size = try checkedSize(width: directory.scalar(256, in: data),
                                          height: directory.scalar(257, in: data),
                                          orientation: directory.short(274, in: data))
                return Page(id: index, size: size, duration: nil, sourceIndex: 0)
            }
            let depth = directories[0].layerDepth(in: data)
            return Self(url: url, pages: pages, isAnimated: false, depth: depth, data: data, tiffPages: directories)
        }

        let dictionary: CFString
        let unclamped: CFString
        let delay: CFString
        switch RasterICC.Container(type as String) {
        case .gif: (dictionary, unclamped, delay) = (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime,
                                                     kCGImagePropertyGIFDelayTime)
        case .png: (dictionary, unclamped, delay) = (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime,
                                                     kCGImagePropertyAPNGDelayTime)
        case .webp: (dictionary, unclamped, delay) = (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime,
                                                      kCGImagePropertyWebPDelayTime)
        case .heif: (dictionary, unclamped, delay) = (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime,
                                                      kCGImagePropertyHEICSDelayTime)
        default: return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        guard count <= maximumCount else { throw IOError.corrupt("invalid picture count") }

        // ImageIO indexes the display images in HEIF. Auxiliary and thumbnail representations
        // are separate metadata and are not part of that index.
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        guard (0..<count).contains(primary) else { throw IOError.corrupt("invalid primary picture index") }
        let indices = [primary] + (0..<count).filter { $0 != primary }
        let items = RasterICC.Container(type as String) == .heif
            ? try HEIFProfile.imageItems(in: data, count: count, primaryIndex: primary) : nil
        let pages = try indices.enumerated().map { index, sourceIndex in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, sourceIndex, nil) as? [CFString: Any] ?? [:]
            let timing = properties[dictionary] as? [CFString: Any]
            let duration = timing?[unclamped] as? Double ?? timing?[delay] as? Double
            let size = try checkedSize(width: properties[kCGImagePropertyPixelWidth] as? Int,
                                      height: properties[kCGImagePropertyPixelHeight] as? Int,
                                      orientation: properties[kCGImagePropertyOrientation] as? Int)
            return Page(id: index, size: size, duration: duration, sourceIndex: sourceIndex, itemID: items?[sourceIndex])
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, primary, nil) as? [CFString: Any]
        return Self(url: url, pages: pages, isAnimated: pages.contains { $0.duration != nil },
                    depth: properties?[kCGImagePropertyDepth] as? Int ?? 32, data: data, tiffPages: [])
    }

    private static func checkedSize(width: Int?, height: Int?, orientation: Int?) throws -> IntSize {
        guard let width, let height, (1...100_000).contains(width), (1...100_000).contains(height) else {
            throw IOError.corrupt("invalid picture dimensions")
        }
        return ImageTiles.orientedSize(width: width, height: height, orientation: orientation ?? 1)
    }

    /// Bounds the retained tile storage and scratch for the largest page before any layer is decoded.
    package func layerCanvasSize() throws -> IntSize {
        let budget = min(2 << 30, Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))
        // Five channels per pixel cover inks with transparency as well as RGBA.
        let bytes = depth <= 8 ? 5 : depth <= 16 ? 10 : PixelFormat.rgba32f.bytesPerPixel
        var retained = 0, scratch = 0
        var canvas = IntSize(width: 0, height: 0)
        for page in pages {
            let size = page.size
            let width = (size.width + Tile.size - 1) / Tile.size * Tile.size
            let height = (size.height + Tile.size - 1) / Tile.size * Tile.size
            retained += width * height * bytes
            scratch = max(scratch, width * height * 32)
            guard retained + scratch <= budget else { throw PageSelectionError.insufficientMemory }
            canvas = IntSize(width: max(canvas.width, size.width), height: max(canvas.height, size.height))
        }
        return canvas
    }

    private func decoder() throws -> (source: CGImageSource, data: Data, indexOffset: Int) {
        let poster = try APNGFrames.withPosterFrame(data)
        let bytes = poster ?? data
        guard let source = CGImageSourceCreateWithData(bytes as CFData, RasterIO.sourceOptions) else {
            throw IOError.corrupt("ImageIO could not read the pictures")
        }
        return (source, bytes, poster == nil ? 0 : 1)
    }

    /// A serial decoder shares ImageIO's animation state during an open operation.
    package final class Reader {
        private let inventory: RasterPages
        private lazy var decoder = Result { try inventory.decoder() }
        private lazy var exactAnimation = Result { try APNGExact16(inventory.data) }

        package init(_ inventory: RasterPages) { self.inventory = inventory }

        package func read(_ index: Int, labProfile: (BitDepth) -> WorkingColorProfile = { _ in .sRGB },
                          settings: InkConversionSettings = .init()) throws -> Document {
            guard inventory.pages.indices.contains(index) else { throw IOError.corrupt("invalid picture index") }
            if !inventory.tiffPages.isEmpty {
                return try RasterIO.readTIFF(inventory.data, page: inventory.tiffPages[index],
                                             labProfile: labProfile, labConversion: settings)
            }
            let page = inventory.pages[index]
            let (source, data, indexOffset) = try decoder.get()
            let sourceIndex = page.sourceIndex + indexOffset
            if index != 0, var exact = try exactAnimation.get()?.read(index) {
                exact.photoMetadata = PhotoMetadataIO.read(source, index: sourceIndex)
                return exact
            }
            return try RasterIO.readPage(source, data: data, index: sourceIndex, itemID: page.itemID,
                                         labProfile: labProfile, labConversion: settings)
        }

        package func readForLayer(_ index: Int, into destination: Document,
                                  labProfile: (BitDepth) -> WorkingColorProfile,
                                  settings: InkConversionSettings) throws -> Document {
            if destination.colorMode != .lab, inventory.tiffPages.indices.contains(index) {
                let page = inventory.tiffPages[index]
                if let photometric = page.short(262, in: inventory.data), photometric == 8 || photometric == 9 {
                    return try RasterIO.readTIFF(inventory.data, page: page,
                                                 labTransfer: LabImageTransfer(destination: destination.colorProfile, settings: settings),
                                                 forPlacement: true)
                }
            }
            return try read(index, labProfile: labProfile, settings: settings)
        }
    }

    /// Serial thumbnail work for one chooser. It checks cancellation before starting each request.
    package actor Thumbnails {
        private let inventory: RasterPages
        private lazy var decoder = try? inventory.decoder()
        private lazy var exactAnimation = try? APNGExact16(inventory.data)
        private var closed = false

        package init(_ inventory: RasterPages) { self.inventory = inventory }

        var thumbnailCacheBytes: Int { exactAnimation?.thumbnailCacheBytes ?? 0 }

        package func close() {
            closed = true
            exactAnimation = nil
            decoder = nil
        }

        package func image(_ index: Int, maxPixels: Int) -> CGImage? {
            guard !closed, !Task.isCancelled, inventory.pages.indices.contains(index), (1...256).contains(maxPixels) else { return nil }
            let page = inventory.pages[index]
            guard (try? FileIO.rasterByteCount(width: page.size.width, height: page.size.height, stride: 8)) != nil else {
                return nil
            }
            if let thumbnail = exactAnimation?.thumbnail(index, maxPixels: maxPixels) {
                return Task.isCancelled ? nil : thumbnail
            }
            guard !Task.isCancelled else { return nil }
            let source: CGImageSource
            let sourceIndex: Int
            if inventory.tiffPages.isEmpty {
                guard let decoder else { return nil }
                (source, sourceIndex) = (decoder.source, page.sourceIndex + decoder.indexOffset)
            } else {
                guard let tiff = inventory.tiffPages[index].source(in: inventory.data, options: RasterIO.sourceOptions) else { return nil }
                (source, sourceIndex) = (tiff, 0)
            }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceShouldCacheImmediately: true,
                           kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary
            return CGImageSourceCreateThumbnailAtIndex(source, sourceIndex, options)
        }
    }
}

enum PageSelectionError: LocalizedError {
    case insufficientMemory

    var errorDescription: String? { "These pictures are too large to open together as layers. Open one picture at a time." }
}
