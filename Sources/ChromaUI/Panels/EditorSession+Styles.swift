// Session operations behind the Layer Style dialog, the Layers panel's effect rows and the Layer ▸ Layer Style
// menu, built on `setLayerStyle` / `setGlobalLight`.
import ChromaCore
import Foundation

extension LayerStyle {
    /// One drawing rule for the whole layer. Only the first effect can choose it.
    func matchingDrawing(of target: LayerStyle?) -> LayerStyle {
        guard let target, !target.isEmpty else { return self }
        var result = self
        result.usesCoverageDrawing = target.usesCoverageDrawing
        return result
    }
}

extension EditorSession {
    /// Says so when effects from `style` look different on `layers`, whose own drawing they took over.
    func explainEffectDrawingChange(in style: LayerStyle, on layers: Set<LayerID>, only kind: LayerEffectKind? = nil) {
        guard style.isEnabled else { return }
        var moved = LayerStyle()
        for effect in LayerEffectKind.present(in: style) where kind == nil || kind == effect { effect.copy(from: style, into: &moved) }
        moved.usesCoverageDrawing = true
        let blendsDifferently = layers.contains { id in
            guard var layer = document.layer(id) else { return false }
            layer.style = moved
            return layer.drawsEffectsOnComposite()
        }
        let affected = blendsDifferently || LayerEffectKind.allCases.contains { effect in
            guard (kind == nil || kind == effect), effect.isEnabled(in: style) else { return false }
            switch effect {
            case .stroke, .dropShadow, .innerShadow, .outerGlow, .innerGlow: return true
            case .gradientOverlay: return style.gradientOverlay?.style != .linear
            case .bevelEmboss, .satin, .colorOverlay, .patternOverlay: return false
            }
        }
        if affected {
            showMessage(layers.count > 1 ? "Effects may look different on some layers." : "Effects may look different on this layer.")
        }
    }
}

// MARK: - Effect kinds

/// The effects, in the order the Layer Style dialog and Layers panel list them.
enum LayerEffectKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case bevelEmboss, stroke, innerShadow, innerGlow, satin, colorOverlay, gradientOverlay, patternOverlay, outerGlow, dropShadow

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bevelEmboss: "Bevel & Emboss"
        case .stroke: "Stroke"
        case .innerShadow: "Inner Shadow"
        case .innerGlow: "Inner Glow"
        case .satin: "Satin"
        case .colorOverlay: "Color Overlay"
        case .gradientOverlay: "Gradient Overlay"
        case .patternOverlay: "Pattern Overlay"
        case .outerGlow: "Outer Glow"
        case .dropShadow: "Drop Shadow"
        }
    }

    func isPresent(in s: LayerStyle) -> Bool {
        switch self {
        case .bevelEmboss: s.bevelEmboss != nil
        case .stroke: s.stroke != nil
        case .innerShadow: s.innerShadow != nil
        case .innerGlow: s.innerGlow != nil
        case .satin: s.satin != nil
        case .colorOverlay: s.colorOverlay != nil
        case .gradientOverlay: s.gradientOverlay != nil
        case .patternOverlay: s.patternOverlay != nil
        case .outerGlow: s.outerGlow != nil
        case .dropShadow: s.dropShadow != nil
        }
    }

    /// Present and switched on (ignores the style's master switch).
    func isEnabled(in s: LayerStyle) -> Bool {
        switch self {
        case .bevelEmboss: s.bevelEmboss?.isEnabled == true
        case .stroke: s.stroke?.isEnabled == true
        case .innerShadow: s.innerShadow?.isEnabled == true
        case .innerGlow: s.innerGlow?.isEnabled == true
        case .satin: s.satin?.isEnabled == true
        case .colorOverlay: s.colorOverlay?.isEnabled == true
        case .gradientOverlay: s.gradientOverlay?.isEnabled == true
        case .patternOverlay: s.patternOverlay?.isEnabled == true
        case .outerGlow: s.outerGlow?.isEnabled == true
        case .dropShadow: s.dropShadow?.isEnabled == true
        }
    }

    /// Switches the effect on or off. Turning on an absent effect adds it with `defaults`' settings. A Pattern Overlay
    /// has no factory pattern, so it stays absent unless `defaults` has one.
    func setEnabled(_ on: Bool, in s: inout LayerStyle, defaults: LayerStyle = LayerStyleDefaults.shared.style) {
        if on, !isPresent(in: s) { copy(from: defaults, into: &s, fallbackToFactory: true) }
        switch self {
        case .bevelEmboss: s.bevelEmboss?.isEnabled = on
        case .stroke: s.stroke?.isEnabled = on
        case .innerShadow: s.innerShadow?.isEnabled = on
        case .innerGlow: s.innerGlow?.isEnabled = on
        case .satin: s.satin?.isEnabled = on
        case .colorOverlay: s.colorOverlay?.isEnabled = on
        case .gradientOverlay: s.gradientOverlay?.isEnabled = on
        case .patternOverlay: s.patternOverlay?.isEnabled = on
        case .outerGlow: s.outerGlow?.isEnabled = on
        case .dropShadow: s.dropShadow?.isEnabled = on
        }
    }

    func remove(from s: inout LayerStyle) {
        switch self {
        case .bevelEmboss: s.bevelEmboss = nil
        case .stroke: s.stroke = nil
        case .innerShadow: s.innerShadow = nil
        case .innerGlow: s.innerGlow = nil
        case .satin: s.satin = nil
        case .colorOverlay: s.colorOverlay = nil
        case .gradientOverlay: s.gradientOverlay = nil
        case .patternOverlay: s.patternOverlay = nil
        case .outerGlow: s.outerGlow = nil
        case .dropShadow: s.dropShadow = nil
        }
    }

    /// Copies this effect from `src` into `dst` (replacing it). When `src` lacks it, `dst` loses it too,
    /// unless `fallbackToFactory` is set, in which case the factory settings are used. Pattern Overlay has none.
    func copy(from src: LayerStyle, into dst: inout LayerStyle, fallbackToFactory: Bool = false) {
        if dst.isEmpty { dst.usesCoverageDrawing = src.usesCoverageDrawing }
        let f = fallbackToFactory
        switch self {
        case .bevelEmboss: dst.bevelEmboss = src.bevelEmboss ?? (f ? BevelEmbossEffect() : nil)
        case .stroke: dst.stroke = src.stroke ?? (f ? StrokeEffect() : nil)
        case .innerShadow: dst.innerShadow = src.innerShadow ?? (f ? InnerShadowEffect() : nil)
        case .innerGlow: dst.innerGlow = src.innerGlow ?? (f ? InnerGlowEffect() : nil)
        case .satin: dst.satin = src.satin ?? (f ? SatinEffect() : nil)
        case .colorOverlay: dst.colorOverlay = src.colorOverlay ?? (f ? ColorOverlayEffect() : nil)
        case .gradientOverlay: dst.gradientOverlay = src.gradientOverlay ?? (f ? GradientOverlayEffect() : nil)
        case .patternOverlay: dst.patternOverlay = src.patternOverlay
        case .outerGlow: dst.outerGlow = src.outerGlow ?? (f ? OuterGlowEffect() : nil)
        case .dropShadow: dst.dropShadow = src.dropShadow ?? (f ? DropShadowEffect() : nil)
        }
    }

    /// Effects present in `s`, in list order.
    static func present(in s: LayerStyle) -> [LayerEffectKind] { allCases.filter { $0.isPresent(in: s) } }
}

/// A page of the Layer Style dialog.
enum LayerStylePage: Hashable, Sendable {
    case blending
    case effect(LayerEffectKind)

    var title: String {
        switch self {
        case .blending: "Blending Options"
        case .effect(let k): k.displayName
        }
    }
}

// MARK: - Make Default / Reset to Default

/// Per-effect defaults saved with "Make Default" (UserDefaults, JSON). New effects start from these.
@MainActor
final class LayerStyleDefaults {
    static let shared = LayerStyleDefaults(store: .standard)
    private let store: UserDefaults
    private let key = "chroma.layerStyleDefaults"

    init(store: UserDefaults) { self.store = store }

    /// Every effect present, with the saved settings where there are any and factory settings otherwise. Pattern Overlay
    /// is left out: it needs a pattern, which `LayerStyleEditor` takes from the library for the settings in `patternOverlay`.
    var style: LayerStyle {
        var s = saved
        s.patternOverlay = nil
        for k in LayerEffectKind.allCases where !k.isPresent(in: s) { k.copy(from: LayerStyle(), into: &s, fallbackToFactory: true) }
        return s
    }

    /// Pattern Overlay's saved settings. Its pattern is only the preset's ID and name on a clear pixel.
    var patternOverlay: PatternOverlayEffect? { saved.patternOverlay }

    private var saved: LayerStyle {
        guard let data = store.data(forKey: key), let s = try? JSONDecoder().decode(LayerStyle.self, from: data) else { return LayerStyle() }
        return s
    }

    // Defaults share a preferences record, but can come from different layers.
    // Older records have a single drawing rule for every saved effect.
    private var legacyDefaults: Set<String> {
        if let names = store.stringArray(forKey: key + ".legacy") { return Set(names) }
        let s = saved
        return s.usesCoverageDrawing == true ? [] : Set(LayerEffectKind.present(in: s).map(\.rawValue))
    }

    func usesCoverageDrawing(for kind: LayerEffectKind) -> Bool? {
        legacyDefaults.contains(kind.rawValue) ? nil : true
    }

    /// Saves `kind`'s settings from `style` as its default.
    func makeDefault(_ kind: LayerEffectKind, from style: LayerStyle) {
        var s = saved
        kind.copy(from: style, into: &s)
        if kind == .patternOverlay, let overlay = s.patternOverlay {
            // The preferences never hold a pattern's pixels. What edits of one document did to the pattern stays behind too.
            let preset = ChromaCore.Pattern(id: overlay.pattern.id, name: overlay.pattern.name, width: 1, height: 1, rgba8: Data(count: 4))
            s.patternOverlay?.fill = PatternFill(pattern: preset, scale: overlay.scale, angle: overlay.angle, offset: overlay.offset,
                                                 linkWithLayer: overlay.linkWithLayer)
            s.patternOverlay?.fill.placement.usesPixelGrid = overlay.fill.placement.usesPixelGrid
        }
        kind.setEnabled(true, in: &s, defaults: s)
        if let data = try? JSONEncoder().encode(s) {
            var legacy = legacyDefaults
            if style.usesCoverageDrawing == true { legacy.remove(kind.rawValue) }
            else { legacy.insert(kind.rawValue) }
            store.set(data, forKey: key)
            store.set(legacy.sorted(), forKey: key + ".legacy")
        }
    }

    /// Replaces `kind` in `style` with its default, keeping whether it was on.
    func resetToDefault(_ kind: LayerEffectKind, in style: inout LayerStyle, using defaults: LayerStyle? = nil) {
        let wasOn = kind.isEnabled(in: style) || !kind.isPresent(in: style)
        var source = defaults ?? self.style
        if defaults == nil { source.usesCoverageDrawing = usesCoverageDrawing(for: kind) }
        kind.copy(from: source, into: &style, fallbackToFactory: true)
        kind.setEnabled(wasOn, in: &style)
    }

    func hasSavedDefault(_ kind: LayerEffectKind) -> Bool { kind.isPresent(in: saved) }
}

// MARK: - Dialog routing

/// Which page the next Layer Style dialog opens on. `DialogRequest.layerStyle(id)` carries only the layer,
/// so callers that want a specific page leave it here first (keyed by session).
@MainActor
enum LayerStyleRouting {
    struct Route: Equatable { var page: LayerStylePage; var enable: Bool }
    static var pending: [UUID: Route] = [:]
}

// MARK: - Session operations

extension EditorSession {
    /// Why `layer` can't take effects, or nil when it can.
    func styleProblem(_ layer: Layer?) -> String? {
        guard let layer else { return "Select a layer first." }
        if layer.kind == .adjustment { return "Adjustment layers can't have effects." }
        return nil
    }

    /// Opens the Layer Style dialog on `page`. With `enable`, an effect page also switches that effect on
    /// (as a live edit, so Cancel takes it away again). The dialog copies the style and writes it back whole, so pending
    /// edits finish first: a transform still to come would move a linked pattern that the copy then puts back.
    func openLayerStyle(_ id: LayerID, page: LayerStylePage = .blending, enable: Bool = false) {
        guard activeDialog == nil, allows(.layerEffects), document.layer(id) != nil else { return }
        if enable, page == .effect(.patternOverlay), let layer = document.layer(id), layer.style?.patternOverlay == nil,
           styleProblem(layer) == nil, let reason = newPatternOverlayReason { showMessage(reason); return }
        endPendingToolEdits()
        // Settling an inline text edit can remove an empty text layer.
        guard document.layer(id) != nil else { return }
        LayerStyleRouting.pending[self.id] = .init(page: page, enable: enable)
        activeDialog = .layerStyle(id)
    }

    /// Layer ▸ Layer Style ▸ Global Light…
    func openGlobalLight() {
        guard activeDialog == nil else { return }
        activeDialog = .globalLight
    }

    /// Eye on one effect row in the Layers panel.
    func setEffectEnabled(_ id: LayerID, _ kind: LayerEffectKind, _ on: Bool) {
        endPendingToolEdits()
        guard var s = document.layer(id)?.style, kind.isPresent(in: s), kind.isEnabled(in: s) != on else { return }
        kind.setEnabled(on, in: &s)
        perform(on ? "Show Effect" : "Hide Effect") { d in d.updateLayer(id) { $0.style = s } }
    }

    /// Eye on the "Effects" row: the style's master switch.
    func setLayerEffectsEnabled(_ id: LayerID, _ on: Bool) {
        endPendingToolEdits()
        guard var s = document.layer(id)?.style, s.isEnabled != on else { return }
        s.isEnabled = on
        perform(on ? "Show Effects" : "Hide Effects") { d in d.updateLayer(id) { $0.style = s } }
    }

    func deleteEffect(_ id: LayerID, _ kind: LayerEffectKind) {
        endPendingToolEdits()
        guard var s = document.layer(id)?.style, kind.isPresent(in: s) else { return }
        kind.remove(from: &s)
        perform("Delete Effect") { d in d.updateLayer(id) { $0.style = s.isEmpty ? nil : s } }
    }

    /// Layer ▸ Layer Style ▸ Hide All Effects / Show All Effects.
    func toggleAllEffects() {
        endPendingToolEdits()
        let styled = document.styledLayers
        guard !styled.isEmpty else { return }
        let show = document.allEffectsHidden
        perform(show ? "Show All Effects" : "Hide All Effects") { d in
            for l in styled { d.updateLayer(l.id) { $0.style?.isEnabled = show } }
        }
    }

    /// Drag the fx badge onto another layer: moves the whole style (⌥ copies it).
    func transferLayerStyle(from source: LayerID, to target: LayerID, copy: Bool) {
        endPendingToolEdits()
        guard source != target, let style = document.layer(source)?.style, styleProblem(document.layer(target)) == nil else { return }
        let replacement = style.matchingDrawing(of: document.layer(target)?.style)
        perform(copy ? "Copy Layer Style" : "Move Layer Style") { d in
            d.updateLayer(target) { $0.style = replacement }
            if !copy { d.updateLayer(source) { $0.style = nil } }
        }
        if replacement.usesCoverageDrawing != style.usesCoverageDrawing { explainEffectDrawingChange(in: replacement, on: [target]) }
    }

    /// Drag one effect row onto another layer: moves that effect (⌥ copies it), replacing the target's own.
    func transferEffect(_ kind: LayerEffectKind, from source: LayerID, to target: LayerID, copy: Bool) {
        endPendingToolEdits()
        guard source != target, var src = document.layer(source)?.style, kind.isPresent(in: src),
              let targetLayer = document.layer(target), styleProblem(targetLayer) == nil else { return }
        var dst = targetLayer.style ?? LayerStyle()
        kind.copy(from: src, into: &dst)
        if !copy { kind.remove(from: &src) }
        perform(copy ? "Copy Effect" : "Move Effect") { d in
            d.updateLayer(target) { $0.style = dst }
            if !copy { d.updateLayer(source) { $0.style = src.isEmpty ? nil : src } }
        }
        if dst.usesCoverageDrawing != src.usesCoverageDrawing { explainEffectDrawingChange(in: dst, on: [target], only: kind) }
    }

    /// Live change from the dialog's Blending Options (no history step; the dialog's OK records one). Nil leaves a value alone.
    func setLayerBlendingLive(_ id: LayerID, blendMode: ChromaCore.BlendMode?, opacity: Float?, fillOpacity: Float?,
                              blendsClippedLayersAsGroup: Bool?, blendsInteriorEffectsAsGroup: Bool?,
                              layerMaskHidesEffects: Bool?, vectorMaskHidesEffects: Bool?) {
        endPendingToolEdits()
        let allowsEffects = allows(.layerEffects)
        let isCMYK = document.colorMode == .cmyk
        document.updateLayer(id) { l in
            if let blendMode, !isCMYK || blendMode == .normal || (blendMode == .passThrough && l.isGroup) {
                l.blendMode = blendMode
            }
            if let opacity { l.opacity = min(max(opacity, 0), 1) }
            if let fillOpacity { l.fillOpacity = min(max(fillOpacity, 0), 1) }
            if allowsEffects, l.kind != .adjustment {
                if let blendsClippedLayersAsGroup { l.blendsClippedLayersAsGroup = blendsClippedLayersAsGroup }
                if let blendsInteriorEffectsAsGroup { l.blendsInteriorEffectsAsGroup = blendsInteriorEffectsAsGroup }
                if let layerMaskHidesEffects, l.mask != nil { l.layerMaskHidesEffects = layerMaskHidesEffects }
                if let vectorMaskHidesEffects, l.vectorMask != nil { l.vectorMaskHidesEffects = vectorMaskHidesEffects }
            }
        }
        onInvalidate?(nil)
    }
}

extension ChromaDocument {
    /// Layers that carry a style.
    var styledLayers: [Layer] { allLayers.filter { $0.style != nil } }

    /// True when at least one layer has effects and every styled layer's effects are hidden.
    var allEffectsHidden: Bool {
        let census = layerCensus()
        return census.styled > 0 && census.enabled == 0
    }

    /// Menu facts need both styles and Merge Visible on every structural change. Check both in one walk.
    /// Only the command itself collects IDs. Its first visible top-level layer receives the merged pixels.
    func layerCensus(merging include: (LayerID) -> Void = { _ in })
        -> (styled: Int, enabled: Int, earlier: Bool, mergeVisibleReason: String?) {
        var styled = 0, enabled = 0, earlier = false, visible = 0
        var blockedClip: String?
        func walk(_ list: [Layer], topLevel: Bool, mergingGroup: Bool) {
            var baseVisible: Bool?
            for l in list {
                if baseVisible == nil || !l.isClippingMask { baseVisible = l.isVisible }
                let shown = l.isVisible && baseVisible == true
                if topLevel && shown {
                    visible += 1
                    include(l.id)
                } else if mergingGroup && l.isVisible && !shown && blockedClip == nil {
                    // Replacing a visible group would discard this clip along with its hidden base.
                    blockedClip = l.name
                }
                if let s = l.style {
                    styled += 1
                    if s.isEnabled { enabled += 1 }
                    if !earlier { earlier = l.usesEarlierDrawing }
                } else if !earlier, l.kind == .gradientFill || l.kind == .patternFill {
                    earlier = l.usesEarlierDrawing
                }
                if case .group(let g) = l.content {
                    walk(g.children, topLevel: false, mergingGroup: topLevel ? shown : mergingGroup)
                }
            }
        }
        walk(layers, topLevel: true, mergingGroup: false)
        let reason = blockedClip.map { "Show the clipping base for “\($0)” before merging." }
        return (styled, enabled, earlier, visible > 1 ? reason : "Only one layer is visible.")
    }

    /// The selected layers (or the active one) include one with a style: what Clear Layer Style acts on.
    var selectionHasStyle: Bool {
        let ids = selectedLayerIDs.isEmpty ? Set(activeLayerID.map { [$0] } ?? []) : selectedLayerIDs
        return ids.contains { layer($0)?.style != nil }
    }
}
