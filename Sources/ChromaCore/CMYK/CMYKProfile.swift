@preconcurrency import ColorSync
import CoreGraphics
import CryptoKit
import Foundation
import PrismColorApple
import PrismColorCore

public enum CMYKColorError: LocalizedError {
    case invalidProfile, unavailableProfile, invalidTransform, conversionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidProfile: "Choose a valid CMYK ICC device profile."
        case .unavailableProfile: "Apple Generic CMYK is unavailable."
        case .invalidTransform: "Chroma could not build this profile conversion."
        case .conversionFailed: "Chroma could not convert the pixel data."
        }
    }
}

/// A portable working profile. Keep the original ICC data, including private tags.
public struct CMYKProfile: Hashable, Sendable {
    public enum Origin: String, Codable, Sendable { case embedded, assigned, assumed }
    public let bytes: Data
    public let digest: SHA256.Digest
    public let name: String
    public let origin: Origin
    /// Independent of the working ICC. A PSD can request untagged output even when it includes a profile.
    package var intentionallyUntagged = false

    package let appleProfile: AppleProfile

    public init(bytes: Data, origin: Origin) throws {
        let profile: AppleProfile
        do {
            profile = try AppleProfile(ICCProfile(bytes: bytes), expecting: .cmyk)
        } catch {
            throw CMYKColorError.invalidProfile
        }
        try self.init(profile, origin: origin)
    }

    private init(_ profile: AppleProfile, origin: Origin) throws {
        // Chroma shows the description ColorSync localizes, not the profile's first description record.
        let bytes = profile.profile.bytes
        guard let description = profile.localizedDescription else { throw CMYKColorError.invalidProfile }

        self.appleProfile = profile
        self.bytes = bytes
        self.digest = SHA256.hash(data: bytes)
        self.name = description.trimmingCharacters(in: .controlCharacters)
        self.origin = origin
    }

    package var colorSpace: CGColorSpace { appleProfile.colorSpace }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.digest == rhs.digest && lhs.origin == rhs.origin && lhs.intentionallyUntagged == rhs.intentionallyUntagged
            && lhs.bytes == rhs.bytes && lhs.name == rhs.name
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(digest)
        hasher.combine(origin)
        hasher.combine(intentionallyUntagged)
    }

    public static func generic() throws -> Self {
        guard let profile = try? AppleProfile.colorSyncNamed(kColorSyncGenericCMYKProfile.takeUnretainedValue())
        else { throw CMYKColorError.unavailableProfile }
        return try Self(profile, origin: .assumed)
    }
}

public extension CMYKProfile {
    /// Explicit separation for RGB inputs in the picker or a custom document background.
    func separating(_ rgb: RGBA, from space: ColorProfile, format: CMYKFormat) throws -> CMYKSample {
        guard let source = space.cgColorSpace.copyICCData() else { throw CMYKColorError.invalidProfile }
        let transform = try InkColorTransform(sourceICC: source as Data, destinationProfile: self)
        let inks = try transform.convert([rgb.r, rgb.g, rgb.b])
        func code(_ v: Float) -> UInt16 { UInt16((clamp(v, 0, 1) * Float(format.maximum)).rounded()) }
        return CMYKSample(ink: SIMD4(code(inks[0]), code(inks[1]), code(inks[2]), code(inks[3])), alpha: code(rgb.a))
    }

    /// D50 Lab distance between a requested sRGB swatch and its quantized press separation.
    func gamutDistance(_ rgb: RGBA, separated: CMYKSample, format: CMYKFormat) throws -> Double {
        let options = InkConversionSettings(compensateBlack: false).options()
        let input = try LabConversion(profile: WorkingColorProfile.sRGB.apple, direction: .deviceToLab, options: options)
            .convert(SIMD4<Double>(rgb.simd))
        let ink = SIMD4<Double>(separated.ink) / Double(format.maximum)
        let proof = try LabConversion(profile: appleProfile, direction: .deviceToLab, options: options).convert(ink)
        return Colorimetry.deltaE76(Lab(input.x, input.y, input.z), Lab(proof.x, proof.y, proof.z))
    }
}
