// What the numbers in a color control mean in a document, and how to show them as that document's canvas shows
// them, so a chip, well or picker never shows a different color from the one the same numbers paint.
//
// - RGB documents: the foreground, background and picker values are numbers in the document's working profile.
// - Managed Grayscale: incoming picker and preset values use sRGB. Authored document colors use gray device
//   codes. The stored case also accepts carrier values from existing documents.
// - Lab, Bitmap and 32-bit Grayscale: numbers in the working profile, projected into the mode when drawn.
// - Elsewhere (no document, CMYK pickers that separate sRGB): sRGB.
//
// Colors are shown through `WorkingColorProfile.displayColor`: tagged with the profile when the canvas tags it,
// converted by the canvas's own display stages otherwise. Stored colors keep their numbers when the active
// document changes; only how they are shown follows the document.
//
// A swatch in the shared Swatches library is an sRGB color. Using one in an RGB, Lab, Bitmap or 32-bit
// Grayscale document converts it into the working profile (relative colorimetric with black point compensation,
// so in-gamut colors look the same); adding one converts the document color back to sRGB, clipping what sRGB
// can't hold.
import ChromaCore
import os
import PrismColorApple
import PrismColorCore
import SwiftUI

enum InterfaceColors: Hashable {
    case sRGB
    case working(WorkingColorProfile)
    /// Managed Grayscale paint colors: sRGB colors that become gray codes in this profile.
    case gray(WorkingColorProfile)
    /// Colors already in the managed Grayscale working space.
    case grayStored(WorkingColorProfile)
    /// Working-profile numbers projected into a mode whose channels are not RGB (Lab, Bitmap, 32-bit Grayscale).
    case projected(WorkingColorProfile, ColorMode)

    /// The meaning of control values in a document of this mode, depth and profile (nil: no profile, as in CMYK).
    init(mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile?) {
        guard let profile, mode != .cmyk else { self = .sRGB; return }
        switch mode {
        case .rgb: self = .working(profile)
        case .grayscale where depth != .thirtyTwo && profile.graySpace != nil: self = .gray(profile)
        default: self = .projected(profile.rgbRepresentation, mode)
        }
    }

    /// What a New Document color means for the document it will create, with the profile `AppModel.newDocument`
    /// gives that document.
    static func newDocument(mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile) -> InterfaceColors {
        if mode == .grayscale, depth != .thirtyTwo { return .gray(profile.graySpace == nil ? .genericGray() : profile) }
        return InterfaceColors(mode: mode, depth: depth, profile: profile.rgbRepresentation)
    }

    /// How colors that already belong to the document are shown.
    var stored: InterfaceColors {
        if case .gray(let p) = self { return .grayStored(p) }
        return self
    }

    /// How a picker presents new values when editing color stored in the document.
    var entering: InterfaceColors {
        if case .grayStored(let p) = self { return .gray(p) }
        return self
    }

    /// Encodes sRGB at the managed Grayscale boundary, preserving other modes' input values.
    func grayCode(_ color: RGBA) -> RGBA {
        if case .gray(let p) = entering { return p.graySpace?.chromeColor(color) ?? color }
        return color
    }

    /// Provides an sRGB starting value for a picker editing an existing gray color.
    func pickerValue(_ color: RGBA) -> RGBA {
        guard case .grayStored(let p) = self, let gray = p.graySpace else { return color }
        return gray.previewInChrome(gray.constrain(color))
    }

    /// The profile the canvas draws these numbers in (nil: sRGB).
    var profile: WorkingColorProfile? {
        switch self {
        case .sRGB: nil
        case .working(let p), .gray(let p), .grayStored(let p), .projected(let p, _): p
        }
    }

    /// True when the numbers are drawn as plain sRGB, so SwiftUI's own sRGB colors and gradients show them exactly.
    var isSRGB: Bool {
        switch self {
        case .sRGB: true
        case .working(let p): p.usesTaggedPresentation && p.digest == WorkingColorProfile.sRGB.digest
        default: false
        }
    }

    /// The space to tag control values with when the canvas shows them that way (sRGB, or a working profile the
    /// canvas tags); nil when they need projecting or converting first.
    var taggedSpace: CGColorSpace? {
        switch self {
        case .sRGB: ColorProfile.sRGB.cgColorSpace
        case .working(let p): p.usesTaggedPresentation ? p.cgColorSpace : nil
        default: nil
        }
    }

    /// The numbers the canvas draws for a control value.
    func documentNumbers(_ color: RGBA) -> RGBA {
        switch self {
        case .sRGB, .working: color
        case .gray: grayCode(color)
        case .grayStored(let p): p.graySpace?.constrain(color) ?? color
        case .projected(let p, let mode): mode.constrained(color, in: p.cgColorSpace)
        }
    }

    /// The color the document gets for a control value, as the canvas shows it.
    func previewCGColor(_ color: RGBA) -> CGColor {
        guard let p = profile else { return color.cgColor(in: ColorProfile.sRGB.cgColorSpace) }
        let numbers = documentNumbers(color)
        do {
            return try p.displayColor(numbers)
        } catch {
            Self.reportFailure(p, error)
            return numbers.cgColor(in: p.rgbRepresentation.cgColorSpace)
        }
    }

    /// The color the document gets for a control value, as SwiftUI draws it.
    func preview(_ color: RGBA) -> Color {
        isSRGB ? color.swiftUIColor : Color(cgColor: previewCGColor(color))
    }

    /// Opaque preview, for chips that show a color without its alpha.
    func opaquePreview(_ color: RGBA) -> Color { preview(color.withAlpha(1)) }

    /// A row-major grid of control values as the canvas shows them: the batch form of `preview`. Lab's projection
    /// (a round trip that leaves the working gamut unchanged) is left out here because it costs a system conversion
    /// per color.
    func previewImage(_ colors: [RGBA], width: Int, height: Int) -> CGImage? {
        guard let p = profile else {
            return Self.image(colors, width: width, height: height, in: ColorProfile.sRGB.cgColorSpace)
        }
        let numbers: [RGBA] = if case .projected(_, .lab) = self { colors } else { colors.map(documentNumbers) }
        do {
            return try p.displayImage(numbers, width: width, height: height)
        } catch {
            Self.reportFailure(p, error)
            return Self.image(numbers, width: width, height: height, in: p.rgbRepresentation.cgColorSpace)
        }
    }

    /// The profile a swatch converts through when it isn't sRGB: RGB's own, and the working profile whose numbers Lab,
    /// Bitmap and 32-bit Grayscale hold.
    private var swatchProfile: WorkingColorProfile? {
        switch self {
        case .working(let p), .projected(let p, _): p.digest == WorkingColorProfile.sRGB.digest ? nil : p
        case .sRGB, .gray, .grayStored: nil
        }
    }

    /// The control value for a shared swatch (sRGB).
    func fromSwatch(_ srgb: RGBA) -> RGBA {
        swatchProfile.flatMap { Self.convert(srgb, from: .sRGB, to: $0) } ?? srgb
    }

    /// The shared swatch (sRGB) for a control value.
    func toSwatch(_ color: RGBA) -> RGBA {
        swatchProfile.flatMap { Self.convert(color, from: $0, to: .sRGB) } ?? color
    }

    private static func convert(_ c: RGBA, from source: WorkingColorProfile, to destination: WorkingColorProfile) -> RGBA? {
        let options = ConversionOptions(intent: .relativeColorimetric, blackPoint: .iso18619, policy: .chroma)
        guard let conversion = try? ColorConversion.make(from: source.apple, to: destination.apple, options: options),
              let rgb = try? conversion.convert([clamp(c.r, 0, 1), clamp(c.g, 0, 1), clamp(c.b, 0, 1)]),
              rgb.count >= 3 else { return nil }
        return RGBA(r: clamp(rgb[0], 0, 1), g: clamp(rgb[1], 0, 1), b: clamp(rgb[2], 0, 1), a: c.a)
    }

    private static func image(_ colors: [RGBA], width: Int, height: Int, in space: CGColorSpace) -> CGImage? {
        guard width > 0, height > 0, colors.count == width * height else { return nil }
        var pixels = PixelBuffer(width: width, height: height)
        for (i, color) in colors.enumerated() { pixels.setPixel(i % width, i / width, color.premultiplied) }
        return pixels.makeCGImage(colorSpace: space)
    }

    // MARK: Failure

    private static let log = Logger(subsystem: "Chroma", category: "InterfaceColors")
    /// Digests of profiles whose display conversion failed; each is logged once.
    private(set) static var failedProfiles: Set<String> = []

    /// The engine could not present a profile: the interface falls back to the system's conversion of the
    /// profile's RGB space, which can differ from the canvas, so the failure is logged (once per profile).
    private static func reportFailure(_ profile: WorkingColorProfile, _ error: any Error) {
        guard failedProfiles.insert(profile.digest).inserted else { return }
        log.error("""
            Color previews for \(profile.displayName, privacy: .public) (\(profile.digest, privacy: .public)) \
            use the system conversion because the display conversion failed: \(String(describing: error), privacy: .public)
            """)
    }
}
