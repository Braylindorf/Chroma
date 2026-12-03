import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCore

/// The exact characterization of encoded document samples and how it was acquired.
public struct WorkingColorProfile: Codable, Hashable, Sendable {
    public enum Origin: String, Codable, Sendable { case embedded, assigned, assumed }

    package let apple: AppleProfile
    public let origin: Origin
    /// A PSD can explicitly request that its device samples be treated as untagged.
    public let intentionallyUntagged: Bool

    private let namedSpace: ColorProfile?
    package let graySpace: GrayWorkingSpace?

    /// True when the RGB layer tag can present this profile's encoded samples directly.
    package let usesTaggedPresentation: Bool

    /// The single power that stands for the profile's tone response in light-domain math such as Exposure.
    package let toneGamma: Float

    public var icc: ICCProfile { apple.profile }
    public var bytes: Data { icc.bytes }
    public var digest: String { icc.digest }
    public let displayName: String
    public var cgColorSpace: CGColorSpace { namedSpace?.cgColorSpace ?? apple.colorSpace }

    /// A legacy name is available only when its system profile has the same bytes.
    public var legacyName: ColorProfile? { namedSpace }

    public init(bytes: Data, origin: Origin, intentionallyUntagged: Bool = false) throws {
        let profile = try ICCProfile(bytes: bytes)
        guard profile.colorModel == .rgb || profile.colorModel == .gray else {
            throw ColorError("Expected an RGB or grayscale working profile.")
        }
        let named = Self.systemProfiles.first { $0.value.digest == profile.digest }?.key
        let apple = try named.flatMap { Self.systemProfiles[$0]?.apple } ?? AppleProfile(profile)
        self.init(apple, namedSpace: named, origin: origin, intentionallyUntagged: intentionallyUntagged,
                  graySpace: profile.colorModel == .gray ? try GrayWorkingSpace(apple) : nil,
                  tagged: named.flatMap { Self.systemProfiles[$0]?.usesTaggedPresentation })
    }

    private init(_ apple: AppleProfile, namedSpace: ColorProfile?, origin: Origin, intentionallyUntagged: Bool,
                 graySpace: GrayWorkingSpace? = nil, tagged: Bool? = nil) {
        // A named space is assigned only after matching the complete ICC payload.
        self.usesTaggedPresentation = tagged ?? Self.canTag(apple, systemSpace: namedSpace)
        self.apple = apple
        self.toneGamma = Self.toneGamma(of: apple.profile)
        self.graySpace = graySpace
        self.namedSpace = namedSpace
        self.displayName = namedSpace?.displayName ?? apple.localizedDescription ?? apple.name
        self.origin = origin
        self.intentionallyUntagged = intentionallyUntagged
    }

    /// The power through the middle of the profile's curve, or the standard 1.8 or 2.2 it is within rounding of
    /// (sRGB's curve gives 2.22). Profiles built from lookup tables have no curve to read and use 2.2.
    private static func toneGamma(of icc: ICCProfile) -> Float {
        guard icc.pcs == "XYZ ", !icc.tagSignatures.contains(where: { ["A2B", "D2B"].contains($0.prefix(3)) }),
              let curve = icc.toneCurves["gTRC"] ?? icc.toneCurves["kTRC"] else { return 2.2 }
        let light: Double
        switch curve {
        case .identity: return 1
        case .gamma(let power): light = pow(0.5, power)
        case .parametric(let p): light = TransferFunction.parametric(p).decode(0.5)
        case .sampled(let samples):
            guard samples.count > 1 else { return 2.2 }
            let position = Double(samples.count - 1) / 2, low = Int(position)
            let high = min(low + 1, samples.count - 1)
            let a = Double(samples[low]), b = Double(samples[high])
            light = (a + (b - a) * (position - Double(low))) / 65535
        }
        guard light > 0, light < 1 else { return 2.2 }
        let power = log(light) / log(0.5)
        return Float([1.8, 2.2].first { abs($0 - power) < 0.03 } ?? clamp(power, 0.5, 4))
    }

    /// Resolves the system spaces used by legacy files and by the existing New Document picker.
    public static func system(_ name: ColorProfile, origin: Origin = .assigned,
                              intentionallyUntagged: Bool = false) -> Self {
        guard let profile = systemProfiles[name] else { preconditionFailure("Missing macOS working profile") }
        return Self(profile.apple, namedSpace: name, origin: origin, intentionallyUntagged: intentionallyUntagged,
                    tagged: profile.usesTaggedPresentation)
    }

    public static let sRGB = system(.sRGB)
    public static let displayP3 = system(.displayP3)
    public static let adobeRGB = system(.adobeRGB)

    private static let systemProfiles = Dictionary(uniqueKeysWithValues: ColorProfile.allCases.map { name in
        guard let bytes = name.cgColorSpace.copyICCData(),
              let icc = try? ICCProfile(bytes: bytes as Data),
              let apple = try? AppleProfile(icc, expecting: .rgb) else {
            preconditionFailure("Missing macOS profile \(name.displayName)")
        }
        return (name, Self(apple, namedSpace: name, origin: .assigned, intentionallyUntagged: false))
    })

    /// Checks the same profile policy for callers and the document engine.
    public func requireRGB(_ operation: ProfileOperation, depth: BitDepth) throws {
        // Chroma's existing Float32 format stores extended encoded RGB. The engine's linear-only
        // rule applies to new profile assignments and conversions, not to preserving these samples.
        let preserving = operation == .display || operation == .export
        let check = depth == .thirtyTwo && preserving ? ProfileOperation.openPreserving : operation
        if case .denied(let reason) = profileCapability(icc, mode: .rgb, depth: depth.rawValue, operation: check) {
            throw ColorError(reason)
        }
    }

    /// The RGB profile used to present or draw these samples in an RGBA buffer.
    public var rgbRepresentation: Self { graySpace?.carrier ?? self }

    /// The macOS characterization assumed for untagged gray files and offered for new documents.
    public static func genericGray(origin: Origin = .assigned, intentionallyUntagged: Bool = false) -> Self {
        Self(genericGrayProfile.apple, namedSpace: nil, origin: origin,
             intentionallyUntagged: intentionallyUntagged, graySpace: genericGrayProfile.graySpace)
    }

    private static let genericGrayProfile: Self = {
        guard let bytes = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)?.copyICCData(),
              let profile = try? Self(bytes: bytes as Data, origin: .assigned) else {
            preconditionFailure("Missing macOS Generic Gray Gamma 2.2 profile")
        }
        return profile
    }()

    /// Recovers the neutral response of the RGB space used by pre-ICC Grayscale documents.
    package static func legacyGray(from rgb: Self) throws -> Self {
        let icc = try GrayWorkingSpace.legacyProfile(rgb)
        return try Self(bytes: icc.bytes, origin: .assumed)
    }

    /// Checks the profile and depth used by managed Grayscale.
    public func requireGray(_ operation: ProfileOperation, depth: BitDepth) throws {
        if case .denied(let reason) = profileCapability(icc, mode: .gray, depth: depth.rawValue, operation: operation) {
            throw ColorError(reason)
        }
        guard depth != .thirtyTwo else { throw ColorError("32-bit Grayscale uses the extended RGB working space.") }
    }

    package func assigned() -> Self {
        Self(apple, namedSpace: namedSpace, origin: .assigned, intentionallyUntagged: false, graySpace: graySpace)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.digest == rhs.digest && lhs.origin == rhs.origin && lhs.intentionallyUntagged == rhs.intentionallyUntagged
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(digest)
        hasher.combine(origin)
        hasher.combine(intentionallyUntagged)
    }

    private enum CodingKeys: String, CodingKey { case bytes, origin, intentionallyUntagged }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(bytes: fields.decode(Data.self, forKey: .bytes), origin: fields.decode(Origin.self, forKey: .origin),
                      intentionallyUntagged: fields.decodeIfPresent(Bool.self, forKey: .intentionallyUntagged) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(bytes, forKey: .bytes)
        try fields.encode(origin, forKey: .origin)
        if intentionallyUntagged { try fields.encode(true, forKey: .intentionallyUntagged) }
    }
}
