// The one decision about whether a catalog profile can be used for New Document, Assign Profile, Convert to
// Profile or a Color Settings default. Pickers grey a row with its answer, the session's dispatch refuses with it,
// and it asks the same functions the document engine asks (`profileCapability` and the `require…` checks on
// `WorkingColorProfile`), so the three layers cannot disagree.
import ChromaCore
import CryptoKit
import Foundation
import PrismColorCatalog
import PrismColorCore

enum ProfileAction: Equatable, Sendable {
    /// A new document in this mode and depth (also Color Settings defaults, checked at 8 bits).
    case create(ColorMode, BitDepth)
    /// Edit ▸ Assign Profile: same mode, numbers kept.
    case assign
    /// Edit ▸ Convert to Profile: numbers change; may change the mode.
    case convert
}

/// The document the action applies to (ignored by `create`).
struct ProfileSubject: Equatable, Sendable {
    var mode: ColorMode
    var depth: BitDepth
    /// The bytes the document holds now, to mark the current row.
    var digest: String?

    init(mode: ColorMode, depth: BitDepth, digest: String? = nil) {
        self.mode = mode; self.depth = depth; self.digest = digest
    }

    init(_ document: Document) {
        let digest: String? = document.colorMode == .cmyk
            ? document.cmykProfile.map { DocumentProfileFacts.hex($0.digest) }
            : document.colorProfile.digest
        self.init(mode: document.colorMode, depth: document.bitDepth, digest: digest)
    }
}

enum ProfileVerdict: Equatable, Sendable {
    case allowed
    /// `short` is what a picker row shows ("Needs 8 or 16 bits"); `detail` is the full reason, shown as the
    /// row's help tag and spoken by VoiceOver, and what dispatch reports.
    case denied(short: String, detail: String)

    var isAllowed: Bool { self == .allowed }
    var detail: String? { if case .denied(_, let d) = self { d } else { nil } }
    var short: String? { if case .denied(let s, _) = self { s } else { nil } }
}

enum ProfileGate {
    static func mode(for model: ProfileColorModel) -> ColorMode? {
        switch model {
        case .rgb: .rgb
        case .gray: .grayscale
        case .cmyk: .cmyk
        default: nil
        }
    }

    static func model(for mode: ColorMode) -> ProfileColorModel? {
        switch mode {
        case .rgb: .rgb
        case .grayscale: .gray
        case .cmyk: .cmyk
        case .bitmap, .lab: nil
        }
    }

    /// Why a document in this mode has no profile to assign or convert, or nil when it has one.
    static func unmanagedReason(_ subject: ProfileSubject) -> String? {
        switch subject.mode {
        case .bitmap: "Bitmap documents are pure black and white, so they don’t use a color profile."
        case .lab: "Lab documents are device-independent, so they don’t use a color profile."
        case .grayscale where subject.depth == .thirtyTwo: "32-bit Grayscale uses the RGB working space. Change to 16 bits first."
        default: nil
        }
    }

    /// The mode and depth a profile leads to: the document's own for Assign, the profile's mode at the closest
    /// depth for Convert (CMYK has no 32 bits), and the requested ones for New Document.
    static func destination(_ model: ProfileColorModel, action: ProfileAction, subject: ProfileSubject) -> (ColorMode, BitDepth)? {
        guard let mode = mode(for: model) else { return nil }
        switch action {
        case .create(let m, let d): return (m, d)
        case .assign: return (subject.mode, subject.depth)
        case .convert: return (mode, mode.clampedDepth(subject.depth))
        }
    }

    /// The engine operation an action asks about.
    static func operation(_ action: ProfileAction) -> ProfileOperation {
        switch action {
        case .create: .createDocument
        case .assign: .assign
        case .convert: .convertTo
        }
    }

    static func decide(_ option: ProfileOption, action: ProfileAction, subject: ProfileSubject) -> ProfileVerdict {
        let model = option.model
        // 1. Can this document take a profile at all, and can the session reach this mode?
        switch action {
        case .create(let mode, _):
            guard self.model(for: mode) == model else {
                return .denied(short: "Not a \(mode.displayName) profile", detail: "Choose a \(mode.displayName) profile for a \(mode.displayName) document.")
            }
        case .assign:
            if let reason = unmanagedReason(subject) { return .denied(short: "Not available", detail: reason) }
            guard self.model(for: subject.mode) == model else {
                return .denied(short: "Use Convert", detail: "Assigning keeps the numbers, so it needs a \(subject.mode.displayName) profile. Use Convert to Profile to change the mode.")
            }
        case .convert:
            if let reason = unmanagedReason(subject) { return .denied(short: "Not available", detail: reason) }
        }
        guard let (destMode, destDepth) = destination(model, action: action, subject: subject) else {
            return .denied(short: "Not supported", detail: "Chroma uses RGB, Grayscale and CMYK profiles.")
        }
        // 2. The engine's policy for this profile, operation and depth.
        let operation = operation(action)
        let capability: CapabilityDecision = if let resolution = option.resolution {
            profileCapability(resolution, mode: model, depth: destDepth.rawValue, operation: operation)
        } else if let icc = option.icc {
            profileCapability(icc, mode: model, depth: destDepth.rawValue, operation: operation)
        } else { .denied("This profile is not available on this Mac.") }
        if case .denied(let reason) = capability {
            return .denied(short: shortReason(option, depth: destDepth, reason: reason), detail: reason)
        }
        if let problem = option.buildProblem { return .denied(short: "Can’t be read", detail: problem) }
        // 3. The Chroma checks the session and document run before they convert.
        do {
            switch model {
            case .rgb:
                guard let profile = option.working else { throw ColorError("This profile is not available on this Mac.") }
                try profile.requireRGB(operation, depth: destDepth)
            case .gray:
                guard let profile = option.working else { throw ColorError("This profile is not available on this Mac.") }
                try profile.requireGray(operation, depth: destDepth)
            case .cmyk:
                guard option.ink != nil else { throw ColorError("This profile is not available on this Mac.") }
                guard destMode == .cmyk, destDepth != .thirtyTwo else { throw ColorError("CMYK documents use 8 or 16 bits.") }
            default:
                throw ColorError("Chroma uses RGB, Grayscale and CMYK profiles.")
            }
        } catch {
            return .denied(short: destDepth == .thirtyTwo ? "Needs 8 or 16 bits" : "Not available", detail: error.localizedDescription)
        }
        return .allowed
    }

    /// A few words for a picker row; the full engine reason stays in the help tag.
    private static func shortReason(_ option: ProfileOption, depth: BitDepth, reason: String) -> String {
        switch option.resolution?.availability {
        case .unavailable(_, .locateFile)?: return "Not installed on this Mac"
        case .unavailable(_, .chooseFile)?: return "Several files match"
        default: break
        }
        let representation = option.entry?.representation ?? option.icc?.representation
        if case .extended? = representation { return "Not supported yet" }
        if case .unavailable? = option.resolution?.availability { return "Not available on this Mac" }
        if depth == .thirtyTwo { return "Needs 8 or 16 bits" }
        return "Not available"
    }

    /// Whether choosing this option would change nothing (it is the document's current profile).
    static func isCurrent(_ option: ProfileOption, subject: ProfileSubject) -> Bool {
        guard let digest = option.digest, let current = subject.digest else { return false }
        return digest == current && mode(for: option.model) == subject.mode
    }
}
