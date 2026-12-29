// The Layer Style dialog's working state: every change is pushed to the document live (no history), OK records
// one "Layer Style" step, Cancel (or the dialog going away without a button) takes the uncommitted edits back.
import ChromaCore
import Observation
import SwiftUI

/// Effect settings types share an on/off switch.
protocol LayerEffectSettings: Equatable { var isEnabled: Bool { get set } }
extension DropShadowEffect: LayerEffectSettings {}
extension InnerShadowEffect: LayerEffectSettings {}
extension OuterGlowEffect: LayerEffectSettings {}
extension InnerGlowEffect: LayerEffectSettings {}
extension BevelEmbossEffect: LayerEffectSettings {}
extension SatinEffect: LayerEffectSettings {}
extension ColorOverlayEffect: LayerEffectSettings {}
extension GradientOverlayEffect: LayerEffectSettings {}
extension PatternOverlayEffect: LayerEffectSettings {}
extension StrokeEffect: LayerEffectSettings {}

@Observable
@MainActor
final class LayerStyleEditor {
    struct Blending: Equatable {
        var mode: ChromaCore.BlendMode
        /// 0…100.
        var opacity: Double
        /// 0…100.
        var fill: Double
        var blendsClippedLayersAsGroup: Bool
        var blendsInteriorEffectsAsGroup: Bool
        var layerMaskHidesEffects: Bool
        var vectorMaskHidesEffects: Bool
    }

    /// What the dialog edits, as the document holds it.
    private struct LiveValues: Equatable {
        var style: LayerStyle?
        var blendMode: ChromaCore.BlendMode
        var opacity: Float
        var fillOpacity: Float
        var blendsClippedLayersAsGroup: Bool
        var blendsInteriorEffectsAsGroup: Bool
        var layerMaskHidesEffects: Bool
        var vectorMaskHidesEffects: Bool
        var light: GlobalLight

        init(_ layer: Layer?, light: GlobalLight) {
            style = layer?.style
            blendMode = layer?.blendMode ?? .normal
            opacity = layer?.opacity ?? 1
            fillOpacity = layer?.fillOpacity ?? 1
            blendsClippedLayersAsGroup = layer?.blendsClippedLayersAsGroup ?? true
            blendsInteriorEffectsAsGroup = layer?.blendsInteriorEffectsAsGroup ?? false
            layerMaskHidesEffects = layer?.layerMaskHidesEffects ?? false
            vectorMaskHidesEffects = layer?.vectorMaskHidesEffects ?? false
            self.light = light
        }

        func write(to layer: inout Layer) {
            layer.style = style
            layer.blendMode = blendMode
            layer.opacity = opacity
            layer.fillOpacity = fillOpacity
            layer.blendsClippedLayersAsGroup = blendsClippedLayersAsGroup
            layer.blendsInteriorEffectsAsGroup = blendsInteriorEffectsAsGroup
            layer.layerMaskHidesEffects = layerMaskHidesEffects
            layer.vectorMaskHidesEffects = vectorMaskHidesEffects
        }
    }

    /// One of the values, and why the document can refuse it.
    private struct Field {
        let differs: (LiveValues, LiveValues) -> Bool
        let copy: (_ from: LiveValues, _ to: inout LiveValues) -> Void
        let refusal: ((Reasons) -> String?)?

        init(_ value: WritableKeyPath<LiveValues, some Equatable>, refusal: ((Reasons) -> String?)? = nil) {
            differs = { $0[keyPath: value] != $1[keyPath: value] }
            copy = { $1[keyPath: value] = $0[keyPath: value] }
            self.refusal = refusal
        }
    }
    private static let fields = [
        Field(\.style, refusal: \.effects),
        Field(\.blendMode, refusal: \.blendMode), Field(\.opacity), Field(\.fillOpacity),
        Field(\.blendsClippedLayersAsGroup, refusal: \.clippedLayers),
        Field(\.blendsInteriorEffectsAsGroup, refusal: \.effects),
        Field(\.layerMaskHidesEffects, refusal: \.layerMask),
        Field(\.vectorMaskHidesEffects, refusal: \.vectorMask),
        Field(\.light),
    ]

    let layerID: LayerID
    let layerName: String
    let layerKind: LayerKind?
    @ObservationIgnored private weak var session: EditorSession?
    @ObservationIgnored private let defaults: LayerStyleDefaults
    @ObservationIgnored private var started = false
    /// OK, Cancel or the dialog's removal ended the edit. A control can still report a value after that (a number
    /// field does as it loses focus), and it must not reach the document.
    @ObservationIgnored private var ended = false
    /// The fields this dialog has written, by their place in `fields`. It leaves every other value to the document.
    @ObservationIgnored private var written: Set<Int> = []
    /// What the last push left in the written fields, which tells this dialog's edits from newer ones.
    @ObservationIgnored private var pushed: LiveValues
    /// What the written fields held before.
    @ObservationIgnored private var replaced: LiveValues

    /// Where the layer was the last time, so a slider doesn't search a large document at every step.
    @ObservationIgnored private var lastPath: [Int] = []

    private var chosenPage: LayerStylePage
    var page: LayerStylePage {
        get { page(given: reasons) }
        set { chosenPage = newValue }
    }
    var style: LayerStyle { didSet { if style != oldValue { push() } } }
    var light: GlobalLight { didSet { if light != oldValue { push() } } }
    var blending: Blending { didSet { if blending != oldValue { push() } } }
    /// Off shows the layer as it was when the dialog opened (the edits are kept).
    var preview = true {
        didSet {
            if preview != oldValue {
                push()
                session?.finishPatternPreview()
            }
        }
    }

    /// What the dialog opened with. Its percentages can round the opacities.
    private let original: LiveValues
    private let originalBlending: Blending
    private var pendingRoute: LayerStyleRouting.Route?
    /// The last preset's pixels as the document keeps them. An effect that is absent asks for its defaults on every read.
    @ObservationIgnored private var presetPixels: PatternFillPixels?

    /// Pure: reads the layer, changes nothing. `start()` applies the requested route.
    init(session: EditorSession, layerID: LayerID, route: LayerStyleRouting.Route?, defaults: LayerStyleDefaults = .shared) {
        let doc = session.document
        let layer = doc.layer(layerID)
        self.layerID = layerID
        self.session = session
        self.defaults = defaults
        layerName = layer?.name ?? ""
        layerKind = layer?.kind
        original = LiveValues(layer, light: doc.globalLight)
        pushed = original
        replaced = original
        originalBlending = Blending(mode: layer?.blendMode ?? .normal, opacity: Double((layer?.opacity ?? 1) * 100),
                                    fill: Double((layer?.fillOpacity ?? 1) * 100),
                                    blendsClippedLayersAsGroup: layer?.blendsClippedLayersAsGroup ?? true,
                                    blendsInteriorEffectsAsGroup: layer?.blendsInteriorEffectsAsGroup ?? false,
                                    layerMaskHidesEffects: layer?.layerMaskHidesEffects ?? false,
                                    vectorMaskHidesEffects: layer?.vectorMaskHidesEffects ?? false)
        style = layer?.style ?? LayerStyle()
        light = doc.globalLight
        blending = originalBlending
        pendingRoute = route
        chosenPage = route?.page ?? .blending
    }

    /// What an absent effect starts from, in the document's colors.
    private func documentDefaults(for k: LayerEffectKind) -> LayerStyle {
        var style = documentDefaults
        style.usesCoverageDrawing = defaults.usesCoverageDrawing(for: k)
        if k == .patternOverlay { style.patternOverlay = defaultPatternOverlay() }
        return style
    }

    private var documentDefaults: LayerStyle {
        guard let session, session.document.usesGrayProfile else { return defaults.style }
        return defaults.style.mappingColors(session.document.grayCodeFromInterface)
    }

    /// Whether the dialog opened on a layer.
    var layerExists: Bool { layerKind != nil }

    // MARK: Reasons

    /// Why the document refuses the dialog's values (nil: it takes them).
    struct Reasons: Equatable {
        let layerIsGone: Bool
        /// Adjustment layers and CMYK documents take no effects.
        let effects: String?
        let blendMode: String?
        let clippedLayers: String?
        let layerMask: String?
        let vectorMask: String?
    }

    private func layer(in document: ChromaDocument) -> Layer? {
        if let layer = document.layer(at: lastPath), layer.id == layerID { return layer }
        guard let path = document.indexPath(of: layerID) else { return nil }
        lastPath = path
        return document.layer(at: path)
    }

    /// A conversion that was running when the dialog opened can finish meanwhile, so the reasons follow the document
    /// instead of keeping what was true at the start. Read them once for an update and pass them on.
    var reasons: Reasons {
        guard let session, case let document = session.snapshot, let layer = layer(in: document) else {
            let gone = "That layer no longer exists."
            return Reasons(layerIsGone: true, effects: gone, blendMode: gone, clippedLayers: gone, layerMask: gone, vectorMask: gone)
        }
        let effects = InkOperation.layerEffects.reason(mode: document.colorMode, depth: document.bitDepth) ?? session.styleProblem(layer)
        let blendMode = document.colorMode == .cmyk ? "CMYK layers support Normal blending. Groups also support Pass Through." : nil
        return Reasons(layerIsGone: false, effects: effects, blendMode: blendMode,
                       clippedLayers: layer.kind == .adjustment ? "Layers can't be clipped to an adjustment layer." : effects,
                       layerMask: effects ?? (layer.mask == nil ? "This layer has no layer mask." : nil),
                       vectorMask: effects ?? (layer.vectorMask == nil ? "This layer has no vector mask." : nil))
    }

    /// Blending Options where effects are refused. A layer deleted since keeps its page, whose global light still applies.
    func page(given reasons: Reasons) -> LayerStylePage {
        reasons.effects == nil || (layerExists && reasons.layerIsGone) ? chosenPage : .blending
    }

    /// Called once when the dialog appears: switches on the effect the dialog was opened for.
    func start() {
        guard !started else { return }
        started = true
        if let session { LayerStyleRouting.pending[session.id] = nil }
        if let r = pendingRoute, r.enable, case .effect(let k) = r.page, !k.isEnabled(in: style) { setEnabled(k, true) }
        pendingRoute = nil
    }

    // MARK: Live push

    /// What the dialog shows, as the document would hold it.
    private var chosen: LiveValues {
        var values = original
        if style != original.style ?? LayerStyle() { values.style = style.isEmpty ? nil : style }
        values.blendMode = blending.mode
        if blending.opacity != originalBlending.opacity { values.opacity = Float(blending.opacity / 100) }
        if blending.fill != originalBlending.fill { values.fillOpacity = Float(blending.fill / 100) }
        values.blendsClippedLayersAsGroup = blending.blendsClippedLayersAsGroup
        values.blendsInteriorEffectsAsGroup = blending.blendsInteriorEffectsAsGroup
        values.layerMaskHidesEffects = blending.layerMaskHidesEffects
        values.vectorMaskHidesEffects = blending.vectorMaskHidesEffects
        values.light = light
        return values
    }

    /// Whether the document still holds what this dialog wrote to a field.
    private func holds(_ i: Int, _ document: LiveValues) -> Bool {
        written.contains(i) && !Self.fields[i].differs(document, pushed)
    }

    /// Writes the values changed here. The others belong to the document, where a command or a conversion can have changed
    /// them since the dialog opened.
    private func push() {
        guard !ended, let session, layerExists else { return }
        session.revertDialogEdits = { [weak self] in self?.cancel() }
        session.endPendingToolEdits()
        let document = LiveValues(layer(in: session.document), light: session.document.globalLight)
        let wanted = preview ? chosen : original, reasons = reasons
        // What is refused here is what `hasChanges` leaves out, so nothing changes without a history step.
        let accepted = Self.fields.indices.filter { Self.fields[$0].refusal?(reasons) == nil }
        var next = document
        for i in accepted {
            let field = Self.fields[i]
            if field.differs(wanted, original) {
                if !holds(i, document) { field.copy(document, &replaced) }
                field.copy(wanted, &next)
                written.insert(i)
            } else if holds(i, document) {
                field.copy(replaced, &next)
            } else {
                // Something else has set it since.
                written.remove(i)
            }
        }
        write(next, over: document, in: session)
        let now = LiveValues(layer(in: session.document), light: session.document.globalLight)
        for i in accepted where written.contains(i) { Self.fields[i].copy(now, &pushed) }
    }

    private func write(_ next: LiveValues, over document: LiveValues, in session: EditorSession) {
        func changed<Value: Equatable>(_ value: KeyPath<LiveValues, Value>) -> Value? {
            next[keyPath: value] == document[keyPath: value] ? nil : next[keyPath: value]
        }
        if next.style != document.style { session.setLayerStyle(layerID, next.style, commit: nil) }
        if let light = changed(\.light) { session.setGlobalLight(light, commit: nil) }
        var blending = next
        (blending.style, blending.light) = (document.style, document.light)
        guard blending != document else { return }
        session.setLayerBlendingLive(layerID, blendMode: changed(\.blendMode), opacity: changed(\.opacity), fillOpacity: changed(\.fillOpacity),
                                     blendsClippedLayersAsGroup: changed(\.blendsClippedLayersAsGroup),
                                     blendsInteriorEffectsAsGroup: changed(\.blendsInteriorEffectsAsGroup),
                                     layerMaskHidesEffects: changed(\.layerMaskHidesEffects),
                                     vectorMaskHidesEffects: changed(\.vectorMaskHidesEffects))
    }

    /// Whether this dialog's edits differ from the last commit. Leaves out the values that the document refuses, so OK records
    /// no step for them.
    var hasChanges: Bool {
        guard let session, !written.isEmpty else { return false }
        let reasons = reasons, document = LiveValues(layer(in: session.document), light: session.document.globalLight)
        let saved = LiveValues(session.committedDocument.layer(layerID), light: session.committedDocument.globalLight)
        return written.contains { i in
            let field = Self.fields[i]
            return field.refusal?(reasons) == nil && holds(i, document) && field.differs(document, saved)
        }
    }

    /// OK: makes sure the document shows the edits and records one history step (none when nothing changed).
    func commit() {
        guard !ended, let session, layerExists else { return }
        preview = true
        push()
        ended = true
        session.finishPatternPreview()
        if hasChanges { session.commit("Layer Style") }
    }

    /// Cancel, and the dialog going away without a button: the values changed here go back to their committed ones without
    /// a history step. Does nothing after OK or an earlier cancel.
    ///
    /// A sheet's content disappears only when its closing animation ends, so something else may have changed these
    /// values by now. Only the ones still as this dialog left them go back, and they go back to the last commit rather
    /// than to the values the dialog opened with.
    func cancel() {
        guard !ended else { return }
        ended = true
        guard let session, !written.isEmpty else { return }
        let saved = LiveValues(session.committedDocument.layer(layerID), light: session.committedDocument.globalLight)
        var next = LiveValues(layer(in: session.document), light: session.document.globalLight)
        for i in written where holds(i, next) { Self.fields[i].copy(saved, &next) }
        session.document.updateLayer(layerID) { next.write(to: &$0) }
        session.document.globalLight = next.light
        session.finishPatternPreview()
        session.invalidate(nil)
    }

    // MARK: Effects

    func isEnabled(_ k: LayerEffectKind) -> Bool { k.isEnabled(in: style) }

    /// Why `k` can't be switched on (nil: it can). A layer with a Pattern Overlay holds its own pattern, so only a new one
    /// needs the library.
    func problem(with k: LayerEffectKind, given reasons: Reasons) -> String? {
        reasons.effects ?? (k == .patternOverlay && style.patternOverlay == nil ? session?.newPatternOverlayReason : nil)
    }

    func setEnabled(_ k: LayerEffectKind, _ on: Bool) {
        let reasons = reasons
        guard reasons.effects == nil else { return }
        let adding = on && !k.isPresent(in: style)
        let source = documentDefaults(for: k)
        k.setEnabled(on, in: &style, defaults: source)
        if adding, k.isPresent(in: style), style.usesCoverageDrawing != source.usesCoverageDrawing {
            session?.explainEffectDrawingChange(in: style, on: [layerID], only: k)
        }
        if on, !k.isPresent(in: style), let reason = patternProblem(given: reasons) { session?.showMessage(reason) }
    }

    /// Settings of one effect. Reading an absent effect shows its defaults; changing anything switches it on.
    func effect<E: LayerEffectSettings>(_ kp: WritableKeyPath<LayerStyle, E?>, _ factory: E) -> Binding<E> {
        Binding(
            get: { self.style[keyPath: kp] ?? self.documentDefaults[keyPath: kp] ?? factory },
            set: { new in
                let current = self.style[keyPath: kp] ?? self.documentDefaults[keyPath: kp] ?? factory
                guard new != current else { return }
                var v = new
                v.isEnabled = true
                if self.style[keyPath: kp] != nil {
                    self.style[keyPath: kp] = v
                } else {
                    var source = LayerStyle()
                    source[keyPath: kp] = v
                    guard let kind = LayerEffectKind.present(in: source).first else { return }
                    source.usesCoverageDrawing = self.defaults.usesCoverageDrawing(for: kind)
                    kind.copy(from: source, into: &self.style)
                    if self.style.usesCoverageDrawing != source.usesCoverageDrawing {
                        self.session?.explainEffectDrawingChange(in: self.style, on: [self.layerID], only: kind)
                    }
                }
            })
    }

    /// Pattern Overlay's settings, or its defaults while it is absent. Nil when there is no pattern for it.
    var patternOverlay: Binding<PatternOverlayEffect>? {
        (style.patternOverlay ?? defaultPatternOverlay()).map { effect(\.patternOverlay, $0) }
    }

    /// Why `patternOverlay` is nil (nil: it isn't). A preset with damaged pixels is found only when it is used.
    func patternProblem(given reasons: Reasons) -> String? {
        guard patternOverlay == nil else { return nil }
        return problem(with: .patternOverlay, given: reasons) ?? session?.newOverlayPattern(preferring: defaults.patternOverlay?.pattern.id).map(EditorSession.unusableFillPattern)
            ?? "Define a pattern first."
    }

    /// The default settings on the preset they were saved with, if the library still has it. Otherwise on `own`, or
    /// without one on the library's choice for a new effect.
    private func defaultPatternOverlay(keeping own: PatternFill? = nil) -> PatternOverlayEffect? {
        guard let session else { return nil }
        let saved = defaults.patternOverlay, id = saved?.pattern.id, preset = session.newOverlayPattern(preferring: id)
        var pixels = own?.storage
        if let preset, own == nil || preset.id == id {
            if presetPixels?.pattern.id != preset.id {
                presetPixels = session.document.constrainPatternFill(PatternFill(pattern: preset)).storage
            }
            if let presetPixels, presetPixels.isValid { pixels = presetPixels }
        }
        guard let pixels else { return nil }
        var overlay = saved ?? PatternOverlayEffect(fill: PatternFill(storage: pixels, placement: .init(scale: 1, angle: 0, offset: .zero, linkWithLayer: true)))
        overlay.fill = PatternFill(storage: pixels, placement: overlay.fill.placement)
        return overlay
    }

    /// Angle that follows the global light when `useGlobal` is on (and moves it for every layer).
    func angle(local: Binding<Double>, useGlobal: Bool) -> Binding<Double> {
        guard useGlobal else { return local }
        return Binding(get: { self.light.angle }, set: { self.light.angle = $0 })
    }

    func altitude(local: Binding<Double>, useGlobal: Bool) -> Binding<Double> {
        guard useGlobal else { return local }
        return Binding(get: { self.light.altitude }, set: { self.light.altitude = $0 })
    }

    func makeDefault(_ k: LayerEffectKind) {
        var s = style
        if !k.isPresent(in: s) {
            // The page shows defaults, not an effect drawn by this layer.
            s = documentDefaults(for: k)
            s.usesCoverageDrawing = true
        }
        if let session, session.document.usesGrayProfile {
            s = s.mappingColors { session.document.previewInterfaceColor(session.document.constrainColor($0)) }
        }
        defaults.makeDefault(k, from: s)
    }

    func resetToDefault(_ k: LayerEffectKind) {
        let adding = !k.isPresent(in: style)
        var start = documentDefaults(for: k)
        if k == .patternOverlay { start.patternOverlay = defaultPatternOverlay(keeping: style.patternOverlay?.fill) }
        defaults.resetToDefault(k, in: &style, using: start)
        if adding, style.usesCoverageDrawing != start.usesCoverageDrawing {
            session?.explainEffectDrawingChange(in: style, on: [layerID], only: k)
        }
    }

    // MARK: List navigation

    /// The pages the list can select.
    var pages: [LayerStylePage] { pages(given: reasons) }

    private func pages(given reasons: Reasons) -> [LayerStylePage] {
        [.blending] + LayerEffectKind.allCases.filter { problem(with: $0, given: reasons) == nil }.map { .effect($0) }
    }

    func movePage(by delta: Int) {
        let reasons = reasons, all = pages(given: reasons)
        guard let i = all.firstIndex(of: page(given: reasons)) else { page = .blending; return }
        page = all[clamp(i + delta, 0, all.count - 1)]
    }

    /// Space in the list: toggles the selected effect.
    func toggleSelected() {
        if case .effect(let k) = page { setEnabled(k, !isEnabled(k)) }
    }
}
