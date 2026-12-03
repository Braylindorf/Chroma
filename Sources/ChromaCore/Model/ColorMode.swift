// CONTRACT. Image ▸ Mode: the document's color mode, channel depth and pixel aspect ratio.
// Shared by the engine (conversion, storage, IO), File ▸ New and the Properties panel. Add freely; keep
// existing names and raw values (they are persisted in templates and `.chroma` files).
import Foundation

/// A document's color mode (Image ▸ Mode).
public enum ColorMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case bitmap, grayscale, rgb, cmyk, lab

    public var id: String { rawValue }
    /// Whether the editor can create and convert documents in this mode.
    public var isEditingSupported: Bool { !supportedDepths.isEmpty }
    public var displayName: String {
        switch self {
        case .bitmap: "Bitmap"
        case .grayscale: "Grayscale"
        case .rgb: "RGB Color"
        case .cmyk: "CMYK Color"
        case .lab: "Lab Color"
        }
    }
    /// Short name for compact UI (status text, tiles): "RGB", "CMYK", "Lab"…
    public var shortName: String {
        switch self {
        case .bitmap: "Bitmap"
        case .grayscale: "Gray"
        case .rgb: "RGB"
        case .cmyk: "CMYK"
        case .lab: "Lab"
        }
    }
    /// The channel depths this mode offers, lowest first.
    public var supportedDepths: [BitDepth] {
        switch self {
        case .bitmap: [.one]
        case .grayscale, .rgb: [.eight, .sixteen, .thirtyTwo]
        case .cmyk, .lab: [.eight, .sixteen]
        }
    }
    /// The default storage for a channel depth supported by this mode.
    public func pixelFormat(for depth: BitDepth) -> PixelFormat {
        if depth == .sixteen, self == .cmyk { return .rgba16f }
        return depth.pixelFormat
    }

    /// The depth picked when switching to this mode and the current depth isn't offered.
    public var defaultDepth: BitDepth { self == .bitmap ? .one : .eight }

    /// `depth` if this mode offers it, else the nearest offered depth.
    public func clampedDepth(_ depth: BitDepth) -> BitDepth {
        if supportedDepths.contains(depth) { return depth }
        return supportedDepths.min { abs($0.rawValue - depth.rawValue) < abs($1.rawValue - depth.rawValue) } ?? defaultDepth
    }
}

/// Bits per channel.
public enum BitDepth: Int, Codable, Sendable, CaseIterable, Identifiable {
    case one = 1, eight = 8, sixteen = 16, thirtyTwo = 32

    /// Default RGB and Grayscale tile storage for this channel depth.
    public var pixelFormat: PixelFormat {
        switch self { case .one, .eight: .rgba8; case .sixteen: .rgba16u; case .thirtyTwo: .rgba32f }
    }

    public var id: Int { rawValue }
    public var displayName: String { self == .one ? "1 Bit" : "\(rawValue) Bits/Channel" }
    /// Compact label: "1-bit", "8-bit"…
    public var shortName: String { "\(rawValue)-bit" }
}

/// Non-square pixel shapes for video work (View ▸ Pixel Aspect Ratio). `ratio` = pixel width ÷ height.
public struct PixelAspectRatio: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var ratio: Double
    public var id: String { name }
    public var isValid: Bool { ratio.isFinite && ratio > 0 && ratio <= 100 && ratio >= 0.01 }
    public var isSquare: Bool { abs(ratio - 1) < 1e-9 }

    public init(name: String, ratio: Double) { self.name = name; self.ratio = ratio }

    public static let square = PixelAspectRatio(name: "Square Pixels", ratio: 1)
    public static let presets: [PixelAspectRatio] = [
        .square,
        PixelAspectRatio(name: "D1/DV NTSC (0.91)", ratio: 0.909_090_9),
        PixelAspectRatio(name: "D1/DV PAL (1.09)", ratio: 1.094_017_1),
        PixelAspectRatio(name: "D1/DV NTSC Widescreen (1.21)", ratio: 1.212_121_2),
        PixelAspectRatio(name: "HDV 1080/DVCPRO HD 720 (1.33)", ratio: 1.333_333_3),
        PixelAspectRatio(name: "D1/DV PAL Widescreen (1.46)", ratio: 1.458_689_5),
        PixelAspectRatio(name: "Anamorphic 2:1 (2)", ratio: 2),
        PixelAspectRatio(name: "DVCPRO HD 1080 (1.5)", ratio: 1.5),
    ]
}
