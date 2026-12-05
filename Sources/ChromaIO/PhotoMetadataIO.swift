import ChromaCore
import Foundation
import ImageIO

/// Which descriptive tags are shared by an export.
public enum ExportMetadata: String, CaseIterable, Identifiable, Sendable {
    case all, copyrightAndContact, none

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .all: "All"
        case .copyrightAndContact: "Copyright and contact only"
        case .none: "None"
        }
    }
}

extension ExportFormat {
    /// A reason when the destination cannot store photo metadata.
    package var metadataUnavailableReason: String? {
        switch self {
        case .bmp: "BMP has no standard place for photo metadata."
        case .hdr: "Radiance has no standard photo metadata fields."
        case .exr: "OpenEXR has no standard EXIF, IPTC or XMP field."
        case .webp where !hasPlatformEncoder: "WebP export requires an encoder on this Mac."
        case .avif where !hasPlatformEncoder: "AVIF export requires an encoder on this Mac."
        default: nil
        }
    }
}

enum PhotoMetadataIO {
    static let psdXMPResource = 1060

    /// ImageIO reconciles EXIF, IPTC, TIFF and XMP tags on the existing source when the
    /// container supports them. This call does not decode an image or thumbnail.
    static func read(_ source: CGImageSource, index: Int = 0) -> PhotoMetadata? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil) else { return nil }
        return filtered(metadata, mode: .all, includeLocation: true).flatMap(packet)
    }

    static func read(packet bytes: Data) -> PhotoMetadata? {
        guard let metadata = metadata(from: bytes) else { return nil }
        return filtered(metadata, mode: .all, includeLocation: true).flatMap(packet)
    }

    static func export(_ metadata: PhotoMetadata?, options: ExportOptions) -> PhotoMetadata? {
        guard let metadata, options.metadata != .none else { return nil }
        if options.metadata == .all, options.includeLocation { return metadata }
        return exportTags(metadata, options: options).flatMap(packet)
    }

    static func exportTags(_ metadata: PhotoMetadata, options: ExportOptions) -> CGImageMetadata? {
        guard options.metadata != .none, let tags = self.metadata(from: metadata.xmpPacket) else { return nil }
        return filtered(tags, mode: options.metadata, includeLocation: options.includeLocation)
    }

    private static func metadata(from bytes: Data) -> CGImageMetadata? {
        guard !bytes.isEmpty, bytes.count <= PhotoMetadata.maximumByteCount,
              let xml = String(data: bytes, encoding: .utf8), !xml.contains("<!DOCTYPE") else { return nil }
        return CGImageMetadataCreateFromXMPData(bytes as CFData)
    }

    private static func packet(_ metadata: CGImageMetadata) -> PhotoMetadata? {
        guard let data = CGImageMetadataCreateXMPData(metadata, nil) else { return nil }
        return PhotoMetadata(xmpPacket: data as Data)
    }

    private static func filtered(_ metadata: CGImageMetadata, mode: ExportMetadata, includeLocation: Bool) -> CGImageMetadata? {
        guard let edited = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        var removed: Set<String> = []
        var roots: Set<String> = []
        let hideLocation = !includeLocation || mode != .all
        let options = [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, options) { path, tag in
            let path = path as String
            guard let colon = path.firstIndex(of: ":"), let tagName = CGImageMetadataTagCopyName(tag) else { return true }
            let end = path[colon...].firstIndex { $0 == "." || $0 == "[" || $0 == "?" } ?? path.endIndex
            let root = String(path[..<end])
            let name = (tagName as String).lowercased()
            let namespace = CGImageMetadataTagCopyNamespace(tag).map { $0 as String } ?? ""
            if end == path.endIndex {
                roots.insert(root)
                if mode == .copyrightAndContact, rightsAndContact[namespace]?.contains(name) != true {
                    removed.insert(root)
                }
            }
            if namespace == "http://ns.apple.com/ImageIO/1.0/" || pixelFields.contains(name)
                || name.contains("thumbnail") || name.hasPrefix("previewimage") || name.hasPrefix("makernote")
                || (hideLocation && (name.hasPrefix("gps") || name.hasPrefix("location") || locationFields.contains(name))) {
                removed.insert(root)
            }
            return true
        }
        guard !roots.isSubset(of: removed) else { return nil }
        for path in removed {
            guard CGImageMetadataRemoveTagWithPath(edited, nil, path as CFString) else { return nil }
        }
        return edited
    }

    private static let pixelFields: Set<String> = [
        "orientation", "imagewidth", "imagelength", "imageheight", "pixelxdimension", "pixelydimension",
        "pixelwidth", "pixelheight", "xresolution", "yresolution", "resolutionunit", "dpiwidth", "dpiheight",
        "colorspace", "iccprofile", "iccprofilename", "profiledescription", "colorcomponents", "bitspersample",
        "samplesperpixel", "compression", "photometricinterpretation", "planarconfiguration", "extrasamples",
        "transferfunction", "whitepoint", "primarychromaticities", "referenceblackwhite", "ycbcrcoefficients",
        "ycbcrsubsampling", "ycbcrpositioning", "componentsconfiguration", "compressedbitsperpixel",
        "stripoffsets", "stripbytecounts", "rowsperstrip", "tilewidth", "tilelength", "tileoffsets", "tilebytecounts",
        "jpeginterchangeformat", "jpeginterchangeformatlength", "nativedigest"
    ]

    private static let locationFields: Set<String> = [
        "latitude", "longitude", "altitude", "geotag", "geolocation", "coordinates", "city", "state", "province",
        "country", "countrycode", "countryname", "countryprimarylocationcode", "countryprimarylocationname",
        "sub-location", "sublocation", "provincestate", "province-state", "worldregion"
    ]

    private static let rightsAndContact: [String: Set<String>] = [
        "http://purl.org/dc/elements/1.1/": ["creator", "rights"],
        "http://ns.adobe.com/tiff/1.0/": ["artist", "copyright"],
        "http://ns.adobe.com/photoshop/1.0/": ["authorsposition", "credit"],
        "http://ns.adobe.com/xap/1.0/rights/": ["marked", "owner", "usageterms", "webstatement", "certificate"],
        "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/": ["creatorcontactinfo"],
        "http://iptc.org/std/Iptc4xmpExt/2008-02-29/": ["copyrightowner", "licensor", "imagecreator"],
        "http://ns.useplus.org/ldf/xmp/1.0/": ["copyrightowner", "licensor", "imagecreator"]
    ]
}

/// The optional native manifest field tolerates damaged metadata independently of the document.
struct NativePhotoMetadata: Codable {
    let value: PhotoMetadata?

    init(_ value: PhotoMetadata) { self.value = value }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let xml = try? container.decode(String.self), xml.utf8.count <= PhotoMetadata.maximumByteCount else {
            value = nil
            return
        }
        value = PhotoMetadataIO.read(packet: Data(xml.utf8))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value { try container.encode(String(decoding: value.xmpPacket, as: UTF8.self)) }
        else { try container.encodeNil() }
    }
}
