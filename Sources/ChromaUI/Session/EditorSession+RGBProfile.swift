import ChromaCore
import PrismColorCore

extension EditorSession {
    /// Assigns a working profile as one history step, leaving the channel numbers intact.
    public func assignRGBProfile(_ profile: WorkingColorProfile) {
        do {
            try document.requireRGBProfile(profile, operation: .assign)
            guard document.colorProfile != profile.assigned() else { return }
            runDocumentConversion("Assign Profile", convert: { try $0.assigningRGBProfile(profile) },
                                  allowsExact16Assignment: true)
        } catch { showMessage(error.localizedDescription) }
    }

    /// Converts to a working profile as one history step. Pending paint commits before the snapshot.
    public func convertRGBProfile(to profile: WorkingColorProfile, intent: RenderingIntent = .relativeColorimetric,
                                  compensateBlack: Bool = true) {
        do {
            try document.requireRGBProfile(profile, operation: .convertTo)
            guard document.colorProfile != profile.assigned() else { return }
            runDocumentConversion("Convert to Profile", convert: {
                try $0.convertingRGBProfile(to: profile, intent: intent, compensateBlack: compensateBlack)
            }, supportsExact16: true)
        } catch { showMessage(error.localizedDescription) }
    }

    /// Cancels the current profile conversion before the result can enter history.
    public func cancelRGBProfileConversion() { cancelInkConversion() }
}
