import ChromaCore
import CoreGraphics
import PrismColorCore

/// Float32 RGB-backed canvas encoding. A direct tag keeps the encoded working samples;
/// managed profiles use linear P3 and extend the light above a bounded ICC input domain.
struct CanvasExtendedProfile {
    let colorSpace: CGColorSpace
    let taggedGamma: Float?
    let extendsProfileInput: Bool

    init?(_ document: Document) {
        guard document.pixelFormat == .rgba32f, document.colorMode != .cmyk else { return nil }
        let profile = document.colorProfile
        if profile.usesTaggedPresentation, let space = CGColorSpaceCreateExtended(document.colorSpace) {
            if profile.legacyName == .sRGB || profile.legacyName == .displayP3 {
                // The macOS profiles may encode the standard sRGB transfer as a sampled curve.
                taggedGamma = 0
            } else {
                switch profile.icc.toneCurves["gTRC"] {
                case .identity: taggedGamma = 1
                case .gamma(let gamma): taggedGamma = Float(gamma)
                case .parametric(let curve) where curve.type == 0: taggedGamma = Float(curve.parameters[0])
                // TaggedPresentation admits the sRGB transfer for embedded parametric tags.
                case .parametric(let curve) where curve.type == 3: taggedGamma = 0
                default: taggedGamma = nil
                }
            }
            if taggedGamma != nil {
                colorSpace = space
                extendsProfileInput = false
                return
            }
        } else {
            taggedGamma = nil
        }
        colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        if case .linear = profile.icc.representation { extendsProfileInput = false }
        else { extendsProfileInput = true }
    }
}
