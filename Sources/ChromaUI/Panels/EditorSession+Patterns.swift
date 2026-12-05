import AppKit
import ChromaCore
import ChromaTools
import Foundation

extension EditorSession {
    var patternStore: PatternPresetStore { app.patternStore ?? .shared }

    /// Why a Pattern Fill layer can't be added (nil: it can).
    var newPatternFillReason: String? { inkReason(.adjustmentLayer) ?? Self.fillLayerReason(patternStore.selectedPattern) }

    /// The pattern a new Pattern Overlay gets: the preset its saved default names, then the selected one, then any. Nil
    /// when none can fill a layer.
    func newOverlayPattern(preferring id: UUID? = nil) -> ChromaCore.Pattern? {
        let store = patternStore
        let candidates = [id.flatMap { id in store.patterns.first { $0.id == id } }, store.selectedPattern].compactMap(\.self)
        return (candidates + store.patterns).first { Self.fillLayerReason($0) == nil }
    }

    /// Why a layer without a Pattern Overlay can't get one (nil: it can).
    var newPatternOverlayReason: String? {
        inkReason(.layerEffects) ?? (newOverlayPattern() == nil ? Self.fillLayerReason(patternStore.selectedPattern) : nil)
    }

    /// Why the menus can't open Layer Style on the active layer's Pattern Overlay. One it has already needs no preset.
    var activePatternOverlayReason: String? { menuFacts.style.activeHasPatternOverlay ? nil : newPatternOverlayReason }

    /// Why a pattern can't fill a layer (nil: it can).
    static func fillLayerReason(_ pattern: ChromaCore.Pattern?) -> String? {
        guard let pattern, !pattern.isEmpty else { return "Define a pattern first." }
        return PatternFillPixels.validSize(pattern.size) ? nil : unusableFillPattern(pattern)
    }

    static func unusableFillPattern(_ pattern: ChromaCore.Pattern) -> String {
        "“\(pattern.name)” can't fill a layer. Choose a pattern of up to 4 megapixels and 16,384 pixels a side."
    }
}

public extension EditorSession {
    /// Tiles the pattern onto the paint target in one undo step, clipped to the selection when present.
    func fillSelection(
        with pattern: ChromaCore.Pattern,
        origin: IntPoint = .zero,
        scale: Double = 100,
        opacity: Float = 1,
        blendMode: ChromaCore.BlendMode = .normal,
        preserveTransparency: Bool = false
    ) {
        guard opacity > 0 else { return }
        endPendingToolEdits()
        if let reason = availability.patternFill { showMessage(reason); return }
        guard !pattern.isEmpty else { showMessage("Select a pattern first."); return }
        if paintTarget == .mask {
            editActiveMask("Fill with Pattern") { mask, d in
                try MaskPixelOps.fill(&mask, canvas: d.size, selection: d.selection, pattern: pattern,
                                      origin: origin, scale: scale,
                                      opacity: opacity, blendMode: blendMode)
            }
            return
        }
        editActivePixels("Fill with Pattern", allowsExact16: true) { r, d in
            PatternOps.fill(
                &r, canvas: d.size, selection: d.selection, pattern: pattern,
                origin: origin, scale: scale, opacity: opacity, blendMode: blendMode,
                preserveTransparency: preserveTransparency || d.activeLayer?.locks.contains(.transparency) == true,
                gray: d.colorProfile.graySpace
            )
        }
    }

    /// Edit ▸ Fill with Pattern: fills with the currently selected pattern in `store`.
    func fillSelectionWithCurrentPattern(store: PatternPresetStore = .shared) {
        guard let pattern = store.selectedPattern else {
            showMessage("No pattern is available.")
            return
        }
        fillSelection(with: pattern)
    }

    /// Captures a new `Pattern` from the active selection (or the active layer's visible pixels)
    /// and saves it into `store`. Returns `nil` when there are no pixels to capture.
    @discardableResult
    func definePattern(named name: String, into store: PatternPresetStore = .shared) -> ChromaCore.Pattern? {
        guard allows(.pattern) else { return nil }
        if let reason = availability.definePattern { showMessage(reason); return nil }
        guard let pattern = capturePattern(named: name) else {
            showMessage("Nothing to define a pattern from.")
            return nil
        }
        store.add(pattern)
        showMessage("Defined pattern “\(pattern.name)” (\(pattern.width) × \(pattern.height)).")
        return pattern
    }

    /// Edit ▸ Define Pattern…: prompts for a pattern name with a preview, then saves it to `store`.
    func promptDefinePattern(into store: PatternPresetStore = .shared) {
        guard allows(.pattern) else { return }
        if let reason = availability.definePattern { showMessage(reason); return }
        let defaultName = store.nextDefaultName()
        guard let preview = capturePattern(named: defaultName) else {
            showMessage("Nothing to define a pattern from.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Pattern Name"
        alert.informativeText = "\(preview.width) × \(preview.height) px from \(document.selection != nil ? "the current selection" : "the active layer")."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        // The captured samples as this document shows them.
        if let cg = PatternPresetStore.preview(preview, side: 128, tiles: false, colors: layerRows.document.profile.interface.stored) {
            alert.icon = NSImage(cgImage: cg, size: NSSize(width: 64, height: 64))
        }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultName
        field.placeholderString = "Pattern name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var saved = preview
            saved.name = trimmed.isEmpty ? defaultName : trimmed
            store.add(saved)
            self?.showMessage("Defined pattern “\(saved.name)” (\(saved.width) × \(saved.height)).")
        }

        if let window = SessionWindows.shared.window(for: self) {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    private func capturePattern(named name: String) -> ChromaCore.Pattern? {
        endPendingToolEdits()
        let d = document
        if d.colorMode == .rgb, d.pixelFormat == .rgba32f, let layer = d.activeLayer {
            if let raster = layer.raster {
                return PatternOps.defineFloat32Pattern(name: name, from: raster, canvas: d.bounds, selection: d.selection)
            }
            let area = (d.selection.map { $0.bounds ?? .zero } ?? d.bounds).intersection(d.bounds)
            do {
                let sample = try compositor.samplePrecise(d, in: area)
                return PatternOps.captureFloat32(name: name, pixels: sample.colors, in: sample.region,
                                                 selection: d.selection)
            } catch {
                showMessage(error.localizedDescription)
                return nil
            }
        }
        if let raster = d.activeLayer?.raster {
            return PatternOps.definePattern(name: name, from: raster, canvas: d.size, selection: d.selection)
        }
        guard d.activeLayer != nil else { return nil }
        if d.exact16BitEditingUnavailableReason != nil {
            do {
                let area = (d.selection?.bounds ?? d.bounds).intersection(d.bounds)
                let raster = try compositor.rasterizingExact16(d, selection: d.selection, region: area)
                return PatternOps.captureExact16(name: name, from: raster, in: area)
            } catch {
                showMessage(error.localizedDescription)
                return nil
            }
        }
        return PatternOps.definePattern(name: name, from: compositeImage(), selection: d.selection)
    }
}
