import ChromaCore

enum MaskAdjustmentField {
    case density, feather

    var label: String { self == .density ? "Density" : "Feather" }

    func value(in settings: MaskAdjustments) -> Double {
        self == .density ? settings.density * 100 : settings.feather
    }

    func replacing(in settings: MaskAdjustments, with value: Double) -> MaskAdjustments {
        switch self {
        case .density: MaskAdjustments(density: value / 100, feather: settings.feather)
        case .feather: MaskAdjustments(density: settings.density, feather: value)
        }
    }
}

extension EditorSession {
    /// Preview one setting live, then record the settled value once when the control commits.
    func setMaskAdjustment(_ field: MaskAdjustmentField, value: Double, for id: LayerID, vector: Bool, commit: Bool) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = document.maskAdjustmentsReason(for: id, vector: vector) {
            showMessage(reason)
            return
        }
        func settings(in document: Document) -> MaskAdjustments? {
            let layer = document.layer(id)
            return vector ? layer?.vectorMask?.adjustments : layer?.mask?.adjustments
        }
        guard let previous = settings(in: document) else { return }
        let next = field.replacing(in: previous, with: value)
        if document.setMaskAdjustments(next, for: id, vector: vector) {
            invalidate(nil)
        }
        if commit, next != settings(in: committedDocument) {
            self.commit("\(vector ? "Vector Mask" : "Layer Mask") \(field.label)")
        }
    }
}
