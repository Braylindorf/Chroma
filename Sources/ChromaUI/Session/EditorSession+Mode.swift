// These session commands are shared by Image ▸ Mode and Properties.
import ChromaCore
import Foundation

extension EditorSession {
    func modeChangeReason(to mode: ColorMode, depth: BitDepth, observed: Bool = false) -> String? {
        guard mode.isEditingSupported else { return "This mode is coming soon." }
        return nil
    }

    /// Converts the document as one undoable step. Large tile conversions run off the main actor.
    func convertMode(to mode: ColorMode, depth: BitDepth, settings: InkConversionSettings = .init()) {
        let depth = mode.clampedDepth(depth)
        let exact = document.exact16BitEditingUnavailableReason != nil
        if let reason = modeChangeReason(to: mode, depth: depth) { showMessage(reason); return }
        guard !isConvertingMode, document.colorMode != mode || document.bitDepth != depth else { return }
        if mode == .cmyk {
            do { convertInks(profile: try document.cmykProfile ?? .generic(), format: depth == .eight ? .cmyk8 : .cmyk16, settings: settings) }
            catch { showMessage(error.localizedDescription) }
            return
        }
        if document.colorMode == .cmyk {
            runDocumentConversion("Convert Mode") { input in
                if mode == .lab {
                    let rgb = try input.convertedFromInks(toRGBAt: depth, settings: settings)
                    return try rgb.convertingLabMode(to: mode, depth: depth, settings: settings)
                }
                if input.prefersExactInkProof || (depth == .sixteen && (mode == .rgb || mode == .grayscale)) {
                    if mode == .rgb || mode == .grayscale {
                        let profile: WorkingColorProfile = mode == .grayscale && depth != .thirtyTwo
                            ? .genericGray() : input.colorProfile.rgbRepresentation
                        return try input.convertedFromInksExactly(to: profile, mode: mode, depth: depth, settings: settings)
                    }
                    var rgb = try input.convertedFromInks(toRGBAt: .thirtyTwo, settings: settings)
                    rgb.convertLegacyColorMode(to: mode, depth: depth)
                    return rgb
                }
                var rgb = try input.convertedFromInks(toRGBAt: depth, settings: settings)
                if mode != .rgb { rgb.convertLegacyColorMode(to: mode, depth: depth) }
                if mode == .grayscale, depth != .thirtyTwo {
                    // Preserve the existing ink-proof projection and characterize its neutral codes.
                    rgb.colorProfile = try .legacyGray(from: rgb.colorProfile)
                }
                return rgb
            }
            return
        }
        if mode == .lab || document.colorMode == .lab {
            runDocumentConversion("Convert Mode", convert: {
                try $0.convertingLabMode(to: mode, depth: depth, settings: settings)
            }, supportsExact16: true)
            return
        }
        if exact, Document.projectsExact16ToLegacy(mode, depth: depth) {
            runDocumentConversion("Convert Mode", convert: {
                try $0.convertingExact16ToLegacy(mode, depth: depth, intent: settings.intent, compensateBlack: settings.compensateBlack)
            }, supportsExact16: true)
            return
        }
        if document.usesGrayProfile || (mode == .grayscale && depth != .thirtyTwo) {
            if exact {
                convertGrayMode(to: mode, depth: depth, intent: settings.intent, compensateBlack: settings.compensateBlack)
            } else {
                convertGrayMode(to: mode, depth: depth)
            }
            return
        }
        if exact {
            runDocumentConversion("Convert Mode", convert: { input in
                var result = input
                result.convertPixelFormat(to: mode.pixelFormat(for: depth))
                return result
            }, supportsExact16: true)
            return
        }
        (canvasHost as? CanvasNSView)?.endTextEditing(commit: true)
        endPendingToolEdits()
        endPreviewIfNeeded()
        let tiles = document.allLayers.reduce(0) { $0 + ($1.raster?.surface.tiles.count ?? 0) }
        if tiles <= 4 {
            perform("Convert Mode") { $0.convertColorMode(to: mode, depth: depth) }
            return
        }

        let original = document
        let revision = documentRevision
        isConvertingMode = true
        let conversion = Task.detached(priority: .userInitiated) {
            var converted = original
            converted.convertColorMode(to: mode, depth: depth)
            return converted
        }
        Task { @MainActor [weak self] in
            var converted = await conversion.value
            guard let self else { return }
            isConvertingMode = false
            endPendingToolEdits()
            guard documentRevision == revision, !isPreviewing else {
                showMessage("The document changed during mode conversion. Try Image ▸ Mode again.")
                return
            }
            converted.pixelAspectRatio = document.pixelAspectRatio
            perform("Convert Mode") { $0 = converted }
        }
    }

    /// Sets the horizontal display correction and marks the file as edited without adding undo history.
    func setPixelAspectRatio(_ par: PixelAspectRatio) {
        guard par.isValid, document.pixelAspectRatio != par else { return }
        endPreviewIfNeeded()
        modifyWithoutHistory { $0.pixelAspectRatio = par }
        var corrected = viewport
        corrected.pixelAspect = par.ratio
        setViewport(corrected, animated: false)
        refreshSavedState()
    }
}
