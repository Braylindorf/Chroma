import PrismColorApple

extension WorkingColorProfile {
    static func canTag(_ profile: AppleProfile, systemSpace: ColorProfile?) -> Bool {
        TaggedPresentation.probe(profile, namedSpace: systemSpace?.cgColorSpace).equivalent
    }
}
