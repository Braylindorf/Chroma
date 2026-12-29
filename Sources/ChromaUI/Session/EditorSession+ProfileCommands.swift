// Edit ▸ Assign Profile and Convert to Profile for RGB, Grayscale and CMYK, and Image ▸ Mode changes that take
// their destination profile and conversion options from Color Settings. Each entry point checks `ProfileGate`
// against the live document (the same answer the dialog showed) and then calls the existing session command, so
// pending tool edits, cancellation and the single history step behave as they do there.
import ChromaCore
import Foundation
import PrismColorCatalog
import PrismColorCore

extension EditorSession {
    /// The live document as the profile gate sees it.
    var profileSubject: ProfileSubject { ProfileSubject(document) }

    /// Why the profile action is unavailable.
    func profileCommandReason(_ action: ProfileAction) -> String? {
        if isConvertingMode { return "A conversion is running. Cancel it or wait for it to finish." }
        return ProfileGate.unmanagedReason(ProfileSubject(mode: menuFacts.colorMode, depth: menuFacts.bitDepth))
    }

    /// Cancels a running profile or mode conversion (Esc on the canvas, the status bar's Cancel). The document
    /// stays as it was. Returns whether one was running.
    @discardableResult
    func cancelRunningConversion() -> Bool {
        guard isConvertingMode, inkConversion != nil else { return false }
        cancelInkConversion()
        showMessage("Conversion cancelled. The document is unchanged.")
        return true
    }

    /// Assigns `option` to the document: the numbers stay, the appearance changes. One history step.
    func assignProfile(_ option: ProfileOption) {
        let subject = profileSubject
        let verdict = ProfileGate.decide(option, action: .assign, subject: subject)
        guard verdict.isAllowed else { showMessage(verdict.detail ?? "This profile can’t be assigned."); return }
        guard !ProfileGate.isCurrent(option, subject: subject) else { return }
        switch option.model {
        case .rgb: if let profile = option.working { assignRGBProfile(profile) }
        case .gray: if let profile = option.working { assignGrayProfile(profile) }
        case .cmyk: if let profile = option.ink { assignInkProfile(profile) }
        default: break
        }
    }

    /// Converts the document into `option`: the appearance stays, the numbers change, and the mode follows the
    /// profile (RGB, Grayscale or CMYK). Runs on the conversion worker; one history step; cancellable.
    func convertProfile(_ option: ProfileOption, settings: InkConversionSettings) {
        let subject = profileSubject
        let verdict = ProfileGate.decide(option, action: .convert, subject: subject)
        guard verdict.isAllowed else { showMessage(verdict.detail ?? "This conversion isn’t available."); return }
        guard !ProfileGate.isCurrent(option, subject: subject),
              let (mode, depth) = ProfileGate.destination(option.model, action: .convert, subject: subject) else { return }
        let intent = settings.intent, black = settings.compensateBlack
        switch (subject.mode, mode) {
        case (.rgb, .rgb):
            if let profile = option.working { convertRGBProfile(to: profile, intent: intent, compensateBlack: black) }
        case (.grayscale, .grayscale):
            if let profile = option.working { convertGrayProfile(to: profile, intent: intent, compensateBlack: black) }
        case (.rgb, .grayscale), (.grayscale, .rgb):
            if let profile = option.working {
                convertGrayMode(to: mode, depth: depth, profile: profile, intent: intent, compensateBlack: black)
            }
        case (.cmyk, .cmyk):
            if let profile = option.ink, let format = document.inkFormat {
                convertInks(profile: profile, format: format, settings: settings)
            }
        case (.rgb, .cmyk), (.grayscale, .cmyk):
            if let profile = option.ink { convertInks(profile: profile, format: depth == .eight ? .cmyk8 : .cmyk16, settings: settings) }
        case (.cmyk, .rgb), (.cmyk, .grayscale):
            if let profile = option.working { convertInks(toWorking: profile, mode: mode, depth: depth, settings: settings) }
        default:
            showMessage("This conversion isn’t available.")
        }
    }

    /// Proofs CMYK to the chosen RGB or Gray profile. The legacy Gray route uses an Adobe RGB intermediate.
    func convertInks(toWorking profile: WorkingColorProfile, mode: ColorMode, depth: BitDepth,
                     settings: InkConversionSettings) {
        runDocumentConversion("Convert to Profile") { input in
            if depth == .sixteen || input.prefersExactInkProof {
                return try input.convertedFromInksExactly(to: profile, mode: mode, depth: depth, settings: settings)
            }
            if mode == .rgb {
                var source = input
                source.colorProfile = profile.assigned()
                return try source.convertedFromInks(toRGBAt: depth, settings: settings)
            }
            var proof = input
            proof.colorProfile = .adobeRGB
            let rgb = try proof.convertedFromInksUsingFloatTiles(settings: settings)
            return try rgb.convertingGrayMode(to: .grayscale, depth: depth, profile: profile,
                                              intent: settings.intent, compensateBlack: settings.compensateBlack)
        }
    }

    /// Image ▸ Mode and the Properties mode menus: a mode change that needs a destination profile uses the one in
    /// Color Settings, with its intent and black point setting. Other changes go to `convertMode` unchanged.
    func changeMode(to mode: ColorMode, depth requested: BitDepth) {
        let depth = mode.clampedDepth(requested)
        guard !isConvertingMode, document.colorMode != mode || document.bitDepth != depth else { return }
        let colorSettings = app.colorSettings
        let settings = colorSettings.conversion
        let source = document.colorMode
        /// The default for the destination, if the engine accepts it there (the check the session repeats).
        func working(_ model: ProfileColorModel) -> WorkingColorProfile? {
            guard let icc = colorSettings.resolvedDefault(for: model, depth: depth),
                  let profile = try? WorkingColorProfile(bytes: icc.bytes, origin: .assigned) else { return nil }
            do {
                if model == .gray { try profile.requireGray(.convertTo, depth: depth) }
                else { try profile.requireRGB(.convertTo, depth: depth) }
                return profile
            } catch { return nil }
        }
        switch (source, mode) {
        case (.rgb, .cmyk), (.grayscale, .cmyk), (.lab, .cmyk), (.bitmap, .cmyk):
            if let icc = colorSettings.resolvedDefault(for: .cmyk), let ink = try? CMYKProfile(bytes: icc.bytes, origin: .assigned) {
                convertInks(profile: ink, format: depth == .eight ? .cmyk8 : .cmyk16, settings: settings)
                return
            }
        case (.cmyk, .rgb), (.cmyk, .grayscale):
            if mode == .rgb || depth != .thirtyTwo, let profile = working(mode == .rgb ? .rgb : .gray) {
                convertInks(toWorking: profile, mode: mode, depth: depth, settings: settings)
                return
            }
        case (.rgb, .grayscale):
            if depth != .thirtyTwo, !document.usesGrayProfile, let profile = working(.gray) {
                convertGrayMode(to: .grayscale, depth: depth, profile: profile, intent: settings.intent,
                                compensateBlack: settings.compensateBlack)
                return
            }
        case (.grayscale, .rgb):
            if document.usesGrayProfile, let profile = working(.rgb) {
                convertGrayMode(to: .rgb, depth: depth, profile: profile, intent: settings.intent,
                                compensateBlack: settings.compensateBlack)
                return
            }
        default: break
        }
        convertMode(to: mode, depth: depth, settings: settings)
    }
}

/// The Color Settings defaults for files that carry no profile, as they are when this is made. A file is read away from
/// the main thread, and the settings can change before it is done.
nonisolated struct AssumedProfiles: Sendable {
    let rgb, gray, cmyk: ICCProfile?

    func workingRGB(depth: BitDepth, untagged: Bool = false) -> WorkingColorProfile? {
        guard let icc = rgb,
              let profile = try? WorkingColorProfile(bytes: icc.bytes, origin: .assumed, intentionallyUntagged: untagged),
              (try? profile.requireRGB(.openPreserving, depth: depth)) != nil else { return nil }
        return profile
    }

    /// Gives a file that carried no profile the Color Settings default for its mode. Only when the reader assumed its
    /// own default (sRGB, Generic Gray Gamma 2.2, Generic CMYK) and this Mac has the chosen profile and can open a
    /// document with it. The numbers are kept.
    func applied(to input: Document) -> Document {
        var doc = input
        switch doc.colorMode {
        case .rgb where doc.colorProfile.origin == .assumed && doc.colorProfile.digest == WorkingColorProfile.sRGB.digest:
            if let profile = workingRGB(depth: doc.bitDepth, untagged: doc.colorProfile.intentionallyUntagged),
               profile.digest != doc.colorProfile.digest {
                doc.colorProfile = profile
            }
        case .grayscale where doc.usesGrayProfile && doc.colorProfile.origin == .assumed
            && doc.colorProfile.digest == WorkingColorProfile.genericGray().digest:
            guard let icc = gray, icc.digest != doc.colorProfile.digest,
                  let profile = try? WorkingColorProfile(bytes: icc.bytes, origin: .assumed,
                                                         intentionallyUntagged: doc.colorProfile.intentionallyUntagged),
                  (try? profile.requireGray(.openPreserving, depth: doc.bitDepth)) != nil else { return doc }
            doc.colorProfile = profile
        case .cmyk where doc.cmykProfile?.origin == .assumed:
            guard let current = doc.cmykProfile, let generic = try? CMYKProfile.generic(), current.digest == generic.digest,
                  let icc = cmyk,
                  var profile = try? CMYKProfile(bytes: icc.bytes, origin: .assumed), profile.digest != current.digest
            else { return doc }
            profile.intentionallyUntagged = current.intentionallyUntagged
            doc.cmykProfile = profile
        default: break
        }
        return doc
    }
}

/// The color settings a file is read with, as they are when the person opens it. The file can wait for others, and be
/// looked at for its pages, before it is read.
nonisolated struct OpeningColors: Sendable {
    let assumed: AssumedProfiles
    let conversion: InkConversionSettings
    private let labEight, labSixteen: WorkingColorProfile

    init(assumed: AssumedProfiles, conversion: InkConversionSettings) {
        self.assumed = assumed
        self.conversion = conversion
        labEight = assumed.workingRGB(depth: .eight) ?? .sRGB
        labSixteen = assumed.workingRGB(depth: .sixteen) ?? .sRGB
    }

    func labProfile(_ depth: BitDepth) -> WorkingColorProfile { depth == .sixteen ? labSixteen : labEight }
}

extension AppModel {
    var openingColors: OpeningColors {
        profileLibrary.load()
        return OpeningColors(assumed: assumedProfiles, conversion: colorSettings.conversion)
    }

    var assumedProfiles: AssumedProfiles {
        let settings = colorSettings
        return AssumedProfiles(rgb: settings.resolvedDefault(for: .rgb), gray: settings.resolvedDefault(for: .gray),
                               cmyk: settings.resolvedDefault(for: .cmyk))
    }
}

extension ProfileResolution {
    /// The resolved bytes, when this Mac has them.
    var availableICC: ICCProfile? {
        if case .available(let icc, _) = availability { return icc }
        return nil
    }
}
