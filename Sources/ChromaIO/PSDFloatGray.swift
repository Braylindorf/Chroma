import ChromaCore
import Foundation
import PrismColorCore

/// Float Gray uses an RGB working profile. Matching all three transfer curves keeps
/// the original device samples, including values outside the nominal unit interval.
enum PSDFloatGray {
    static func carrier(_ bytes: Data, untagged: Bool) throws -> WorkingColorProfile {
        let gray = try ICCProfile(bytes: bytes)
        guard gray.colorModel == .gray, gray.pcs == "XYZ ", gray.deviceToPCSTags.isEmpty,
              let curve = gray.toneCurves["kTRC"] else {
            throw IOError.unsupportedFormat("grayscale profile without a single transfer curve")
        }
        let profile = try GrayWorkingSpace.carrier(curve: curve, origin: .embedded, intentionallyUntagged: untagged)
        try profile.requireRGB(.openPreserving, depth: .thirtyTwo)
        return profile
    }

    static func grayICC(_ profile: WorkingColorProfile) throws -> Data {
        let rgb = profile.icc
        if rgb.deviceToPCSTags.isEmpty, let curve = rgb.toneCurves["rTRC"],
           curve == rgb.toneCurves["gTRC"], curve == rgb.toneCurves["bTRC"] {
            return try ICCWriter.gray(white: .d65, curve: curve, description: "Chroma Gray", copyright: "Chroma").bytes
        }
        // A document converted from RGB can instead have three different curves.
        return try WorkingColorProfile.legacyGray(from: profile).bytes
    }
}
