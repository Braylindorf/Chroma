extension Document {
    package func maskAdjustmentsReason(for id: LayerID?, vector: Bool) -> String? {
        guard let id, let layer = layer(id) else { return "Select a layer first." }
        if vector {
            guard layer.vectorMask != nil else { return "The layer has no vector mask." }
            return Self.vectorMaskLockReason(layer.locks)
        }
        guard layer.mask != nil else { return "The layer has no mask." }
        if let reason = InkOperation.maskApplication.reason(mode: colorMode, depth: bitDepth) { return reason }
        guard layer.locks.contains(.pixels) || layer.locks.contains(.transparency) else { return nil }
        if colorMode == .cmyk { return CMYKDocumentError.lockedMaskApplication.errorDescription }
        return "Unlock pixels and transparency to change the layer mask."
    }

    @discardableResult
    package mutating func setMaskAdjustments(_ settings: MaskAdjustments, for id: LayerID, vector: Bool) -> Bool {
        guard maskAdjustmentsReason(for: id, vector: vector) == nil, let layer = layer(id) else { return false }
        let previous = vector ? layer.vectorMask?.adjustments : layer.mask?.adjustments
        guard previous != settings else { return false }
        updateLayer(id) {
            if vector { $0.vectorMask?.adjustments = settings }
            else { $0.mask?.adjustments = settings }
        }
        return true
    }
}
