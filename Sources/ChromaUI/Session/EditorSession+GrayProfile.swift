import ChromaCore
import PrismColorCore

extension EditorSession {
    /// Assigns a gray profile while keeping the original codes.
    public func assignGrayProfile(_ profile: WorkingColorProfile) {
        do {
            try document.requireGrayProfile(profile, operation: .assign)
            guard document.colorProfile != profile.assigned() else { return }
            runDocumentConversion("Assign Profile", convert: { try $0.assigningGrayProfile(profile) },
                                  allowsExact16Assignment: true)
        } catch { showMessage(error.localizedDescription) }
    }

    /// Converts to another gray profile after pending tool edits commit.
    public func convertGrayProfile(to profile: WorkingColorProfile, intent: RenderingIntent = .relativeColorimetric,
                                   compensateBlack: Bool = true) {
        do {
            try document.requireGrayProfile(profile, operation: .convertTo)
            guard document.colorProfile != profile.assigned() else { return }
            runDocumentConversion("Convert to Profile", convert: {
                try $0.convertingGrayProfile(to: profile, intent: intent, compensateBlack: compensateBlack)
            }, supportsExact16: true)
        } catch { showMessage(error.localizedDescription) }
    }

    /// Runs the managed Gray mode transition with an optional explicit destination profile.
    public func convertGrayMode(to mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile? = nil,
                                intent: RenderingIntent = .relativeColorimetric, compensateBlack: Bool = true) {
        if let reason = modeChangeReason(to: mode, depth: depth) {
            showMessage(reason)
            return
        }
        do {
            _ = try document.grayModeDestination(to: mode, depth: mode.clampedDepth(depth), profile: profile)
            runDocumentConversion("Convert Mode", convert: {
                try $0.convertingGrayMode(to: mode, depth: depth, profile: profile,
                                         intent: intent, compensateBlack: compensateBlack)
            }, supportsExact16: true)
        } catch { showMessage(error.localizedDescription) }
    }

    /// Cancels a managed Gray profile or mode conversion before publication.
    public func cancelGrayProfileConversion() { cancelInkConversion() }
}
