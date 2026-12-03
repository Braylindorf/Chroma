// What the Color panel needs from a document: the swatches it edits, what their numbers mean, and the recent colors.
import ChromaCore
import ChromaTools
import PrismColorCore

extension EditorSession {
    // MARK: Swatches

    /// The swatch painted with now: an ink recipe in a CMYK document's pixel target, plain numbers everywhere else.
    func paintSwatch(_ target: ColorTarget) -> PaintSwatch {
        if menuFacts.colorMode == .cmyk, let inks = activeInkSwatches {
            return .ink(target == .foreground ? inks.foreground : inks.background)
        }
        return .color(target == .foreground ? app.foregroundColor : app.backgroundColor)
    }

    func setPaintSwatch(_ swatch: PaintSwatch, _ target: ColorTarget) {
        switch swatch {
        case .ink(let sample): setInk(sample, target: target)
        case .color(let c): if target == .foreground { app.foregroundColor = c } else { app.backgroundColor = c }
        }
    }

    /// Paints with a recent color: converted into the working profile in RGB and Lab, separated into inks in CMYK.
    func setPaintSwatch(recent: RGBA, _ target: ColorTarget) {
        if menuFacts.colorMode == .cmyk, activeInkSwatches != nil {
            setInk(separating: recent, target: target)
        } else {
            setPaintSwatch(.color(layerRows.document.profile.interface.numbered.fromSwatch(recent)), target)
        }
    }

    // MARK: Modes

    /// The profile behind CMYK numbers: the document's own, or the Color Settings default when this Mac has it.
    private var panelPress: CMYKProfile? {
        if menuFacts.colorMode == .cmyk { return inkSwatches?.profile }
        return app.profileLibrary.optionNow(app.colorSettings.profileID(for: .cmyk))?.ink
    }

    func unavailableReason(_ mode: ColorPanelMode) -> String? {
        guard mode == .cmyk, panelPress == nil else { return nil }
        return "The CMYK profile in Color Settings isn’t on this Mac. Choose another in Edit ▸ Color Settings."
    }

    var colorModels: ColorModelConverter {
        let settings = app.colorSettings, cmyk = menuFacts.colorMode == .cmyk
        return .for(.init(interface: layerRows.document.profile.interface, ink: cmyk ? activeInkSwatches?.format : nil,
                          press: panelPress,
                          gray: app.profileLibrary.optionNow(settings.profileID(for: .gray))?.working ?? .genericGray(),
                          // Swatches of CMYK documents separate and preview with the pickers' defaults.
                          settings: cmyk ? InkConversionSettings() : settings.conversion))
    }

    // MARK: Recent colors

    /// Runs an edit that uses `paint` and, when it made a history step, puts the color first in the recent colors.
    /// Commands end pending tool edits before calling it, so an older stroke's step isn't taken for theirs.
    func recordingPaint(_ paint: UsedPaint, _ edit: () -> Void) {
        let before = history.current.id
        edit()
        guard history.current.id != before, let color = recentColor(paint) else { return }
        app.colorPanel.use(color)
    }

    private func recentColor(_ paint: UsedPaint) -> RGBA? {
        switch paint {
        case .ink(let sample):
            guard sample.alpha > 0, let format = document.inkFormat, let profile = document.cmykProfile else { return nil }
            return try? InkPreviewTransforms.for(profile).preview([sample], format: format).first
        case .color(let c):
            guard c.a > 0 else { return nil }
            return layerRows.document.profile.interface.numbered.toSwatch(document.previewInterfaceColor(c))
        }
    }
}

private extension InterfaceColors {
    /// Lab, Bitmap and 32-bit Grayscale hold working-profile numbers, which convert to and from sRGB as RGB's do.
    var numbered: InterfaceColors {
        if case .projected(let p, _) = self { return .working(p) }
        return self
    }
}
