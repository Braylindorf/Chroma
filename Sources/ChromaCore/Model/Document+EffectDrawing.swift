extension Document {
    /// Switches every effect and fill to current drawing, including those in hidden and locked groups.
    /// Returns false when the document cannot change or already uses current drawing throughout.
    package mutating func updateEffectsAndFills() -> Bool {
        guard InkOperation.layerEffects.reason(mode: colorMode, depth: bitDepth) == nil,
              layerTree.contains(where: { $0.layer.usesEarlierDrawing }) else { return false }
        for index in layers.indices {
            layers[index].editTree { $0.updateDrawing() }
        }
        return true
    }
}

extension Layer {
    /// Counts stored settings even if the effect is off or both drawing rules give the same picture.
    package var usesEarlierDrawing: Bool {
        if let style {
            if style.usesCoverageDrawing != true { return true }
            if let overlay = style.patternOverlay, overlay.fill.placement.usesPixelGrid != true { return true }
        }
        switch content {
        case .gradientFill(let fill): return fill.usesCoverageDrawing != true
        case .patternFill(let fill): return fill.placement.usesPixelGrid != true
        default: return false
        }
    }

    fileprivate mutating func updateDrawing() {
        guard usesEarlierDrawing else { return }
        style?.updateDrawing()
        switch content {
        case .gradientFill(var fill):
            // reflectedAngle is the on-screen direction. The PSD writer accounts for the axis change.
            fill.usesCoverageDrawing = true
            content = .gradientFill(fill)
        case .patternFill(var fill):
            fill.placement.usesPixelGrid = true
            content = .patternFill(fill)
        default: break
        }
    }
}

private extension LayerStyle {
    mutating func updateDrawing() {
        patternOverlay?.fill.placement.usesPixelGrid = true
        guard usesCoverageDrawing != true else { return }
        usesCoverageDrawing = true
        // Angle effects turn the other way on the pixel axis. Stroke has no Reverse switch,
        // so reverse its stops and give each segment its reflected midpoint.
        if gradientOverlay?.style == .angle { gradientOverlay?.reverse.toggle() }
        if stroke?.gradientStyle == .angle, var ramp = stroke?.gradient {
            let stops = ramp.stops.sorted { $0.location < $1.location }
            ramp.stops = stops.indices.reversed().map { i in
                Gradient.Stop(location: 1 - stops[i].location, color: stops[i].color,
                              midpoint: i > 0 ? 1 - stops[i - 1].midpoint : stops[stops.count - 1].midpoint)
            }
            stroke?.gradient = ramp
        }
    }
}
