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
    }

    /// What the dialog edits, as the document holds it.
    private struct LiveValues {
        var style: LayerStyle?
        var blendMode: ChromaCore.BlendMode
        var opacity: Float
        var fillOpacity: Float
        var light: GlobalLight

        init(_ layer: Layer?, light: GlobalLight) {
            style = layer?.style
            blendMode = layer?.blendMode ?? .normal
            opacity = layer?.opacity ?? 1
            fillOpacity = layer?.fillOpacity ?? 1
            self.light = light
        }
    }

    let layerID: LayerID
    let layerName: String
    let layerKind: LayerKind?
    /// Why the layer can't take effects (adjustment layers), or nil.
    let effectsProblem: String?
    @ObservationIgnored private weak var session: EditorSession?
    @ObservationIgnored private let defaults: LayerStyleDefaults
    @ObservationIgnored private var started = false
    /// OK, Cancel or the dialog's removal ended the edit. A control can still report a value after that (a number
    /// field does as it loses focus), and it must not reach the document.
    @ObservationIgnored private var ended = false
    /// What the last push left in the document, so cancelling can tell this dialog's edits from newer ones.
    @ObservationIgnored private var pushed: LiveValues?

    var page: LayerStylePage
    var style: LayerStyle { didSet { if style != oldValue { push() } } }
    var light: GlobalLight { didSet { if light != oldValue { push() } } }
    var blending: Blending { didSet { if blending != oldValue { push() } } }
    /// Off shows the layer as it was when the dialog opened (the edits are kept).
    var preview = true { didSet { if preview != oldValue { push() } } }
    /// Bumped by Reset to Default / Make Default so the pane can say what happened.
    private(set) var defaultsRevision = 0

    private let originalStyle: LayerStyle?
    private let originalLight: GlobalLight
    private let originalBlending: Blending
    private var pendingRoute: LayerStyleRouting.Route?

    /// Pure: reads the layer, changes nothing. `start()` applies the requested route.
    init(session: EditorSession, layerID: LayerID, route: LayerStyleRouting.Route?, defaults: LayerStyleDefaults = .shared) {
        let doc = session.document
        let layer = doc.layer(layerID)
        self.layerID = layerID
        self.session = session
        self.defaults = defaults
        layerName = layer?.name ?? ""
        layerKind = layer?.kind
        effectsProblem = layer == nil ? "That layer no longer exists." : session.styleProblem(layer)
        originalStyle = layer?.style
        originalLight = doc.globalLight
        originalBlending = Blending(mode: layer?.blendMode ?? .normal, opacity: Double((layer?.opacity ?? 1) * 100),
                                    fill: Double((layer?.fillOpacity ?? 1) * 100))
        style = layer?.style ?? LayerStyle()
        light = doc.globalLight
        blending = originalBlending
        pendingRoute = route
        page = route?.page ?? .blending
        if effectsProblem != nil { page = .blending }
    }

    private var documentDefaults: LayerStyle {
        guard let session, session.document.usesGrayProfile else { return defaults.style }
        return defaults.style.mappingColors(session.document.grayCodeFromInterface)
    }

    var layerExists: Bool { layerKind != nil }
    /// Fill opacity applies to layers with content of their own.
    var fillProblem: String? {
        layerKind == .group || layerKind == .adjustment ? "Fill applies to layers with content." : nil
    }

    /// Called once when the dialog appears: switches on the effect the dialog was opened for.
    func start() {
        guard !started else { return }
        started = true
        if let session { LayerStyleRouting.pending[session.id] = nil }
        if let r = pendingRoute, r.enable, case .effect(let k) = r.page, effectsProblem == nil, !k.isEnabled(in: style) {
            k.setEnabled(true, in: &style, defaults: documentDefaults)
        }
        pendingRoute = nil
    }

    // MARK: Live push

    private func push() {
        guard !ended, let session, layerExists else { return }
        let s = preview ? style : (originalStyle ?? LayerStyle())
        let l = preview ? light : originalLight
        let b = preview ? blending : originalBlending
        session.setLayerStyle(layerID, s, commit: nil)
        session.setGlobalLight(l, commit: nil)
        session.setLayerBlendingLive(layerID, blendMode: b.mode, opacity: Float(b.opacity / 100), fillOpacity: Float(b.fill / 100))
        pushed = LiveValues(session.document.layer(layerID), light: session.document.globalLight)
    }

    private var normalizedStyle: LayerStyle? { style.isEmpty ? nil : style }

    var hasChanges: Bool {
        normalizedStyle != originalStyle || light != originalLight || blending != originalBlending
    }

    /// OK: makes sure the document shows the edits and records one history step (none when nothing changed).
    func commit() {
        guard !ended, let session, layerExists else { return }
        preview = true
        push()
        ended = true
        if hasChanges { session.commit("Layer Style") }
    }

    /// Cancel, and the dialog going away without a button: the layer's style and blending and the global light go
    /// back to their committed values without a history step. Does nothing after OK or an earlier cancel.
    ///
    /// A sheet's content disappears only when its closing animation ends, so something else may have changed these
    /// values by now. Only the ones still as this dialog left them go back, and they go back to the last commit rather
    /// than to the values the dialog opened with.
    func cancel() {
        guard !ended else { return }
        ended = true
        guard let session, let pushed else { return }
        let saved = LiveValues(session.committedDocument.layer(layerID), light: session.committedDocument.globalLight)
        session.document.updateLayer(layerID) { layer in
            if layer.style == pushed.style { layer.style = saved.style }
            if layer.blendMode == pushed.blendMode { layer.blendMode = saved.blendMode }
            if layer.opacity == pushed.opacity { layer.opacity = saved.opacity }
            if layer.fillOpacity == pushed.fillOpacity { layer.fillOpacity = saved.fillOpacity }
        }
        if session.document.globalLight == pushed.light { session.document.globalLight = saved.light }
        session.invalidate(nil)
    }

    // MARK: Effects

    func isEnabled(_ k: LayerEffectKind) -> Bool { k.isEnabled(in: style) }

    func setEnabled(_ k: LayerEffectKind, _ on: Bool) {
        guard effectsProblem == nil else { return }
        k.setEnabled(on, in: &style, defaults: documentDefaults)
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
                self.style[keyPath: kp] = v
            })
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
        if !k.isPresent(in: s) { k.copy(from: documentDefaults, into: &s, fallbackToFactory: true) }
        if let session, session.document.usesGrayProfile {
            s = s.mappingColors { session.document.previewInterfaceColor(session.document.constrainColor($0)) }
        }
        defaults.makeDefault(k, from: s)
        defaultsRevision += 1
    }

    func resetToDefault(_ k: LayerEffectKind) {
        defaults.resetToDefault(k, in: &style, using: documentDefaults)
        defaultsRevision += 1
    }

    // MARK: List navigation

    var pages: [LayerStylePage] { [.blending] + LayerEffectKind.allCases.map { .effect($0) } }

    func movePage(by delta: Int) {
        let all = effectsProblem == nil ? pages : [.blending]
        guard let i = all.firstIndex(of: page) else { page = .blending; return }
        page = all[clamp(i + delta, 0, all.count - 1)]
    }

    /// Space in the list: toggles the selected effect.
    func toggleSelected() {
        if case .effect(let k) = page { setEnabled(k, !isEnabled(k)) }
    }
}
