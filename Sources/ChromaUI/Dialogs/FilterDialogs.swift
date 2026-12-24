// Filter ▸ <kind>… and Image ▸ Adjustments ▸ <kind>… dialogs with live canvas preview.
import ChromaCore
import ChromaRender
import SwiftUI

// MARK: - Filter dialog

struct FilterDialog: View {
    var kind: FilterKind
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var filter: Filter?
    @State private var preview = LayerPreview()
    @State private var problem: String?

    var body: some View {
        let colors = session.layerRows.document.profile.interface
        let current = filter ?? kind.defaultValue(foreground: colors.grayCode(app.foregroundColor),
                                                  background: colors.grayCode(app.backgroundColor))
        DialogFrame(title: kind.displayName, okDisabledReason: problem ?? preview.okDisabledReason, onOK: ok, onCancel: cancel) {
            if let problem {
                InlineError(text: problem)
            } else {
                FilterEditor(filter: Binding(get: { current }, set: { filter = $0 }), canvas: session.snapshot.size)
                    .disabled(preview.isCommitting)
                if let e = preview.error { InlineError(text: e) }
            }
        } accessory: {
            Toggle("Preview", isOn: Binding(get: { preview.isEnabled }, set: { on in
                preview.setEnabled(on, session, edit(current))
            }))
            .toggleStyle(.chroma)
            .help("Preview on the canvas")
            .disabled(because: problem ?? preview.commitReason)
        }
        .onAppear {
            if filter == nil { filter = current }
            problem = session.filterReason(kind) ?? preview.begin(session)
            preview.update(session, delay: .zero, edit(current))
        }
        .onChange(of: filter) { _, f in if let f { preview.update(session, edit(f)) } }
        .onDisappear { preview.cancel(session) }
    }

    private func edit(_ f: Filter) -> LayerPreview.Edit {
        let engine = session.filterEngine
        let mode = session.document.colorMode
        let format = session.document.pixelFormat
        return LayerPreview.Edit(
            pixels: { try engine.applyDocumentFilter(f, to: &$0, canvas: $1, selection: $2, mode: mode, pixelFormat: format) },
            mask: { try engine.apply(f, to: &$0, canvas: $1, selection: $2) }
        )
    }

    private func ok() {
        guard let f = filter else { return }
        preview.commit(session, name: kind.displayName, edit(f)) {
            session.recordLastFilter(f)   // Filter ▸ Last Filter (⌃⌘F) repeats it
            close()
        }
    }
    private func cancel() { preview.cancel(session); close() }
}

/// Controls for one filter's parameters (ranges follow the comments in `Filter.swift`).
struct FilterEditor: View {
    @Binding var filter: Filter
    var canvas: IntSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            switch filter {
            case .gaussianBlur(let r):
                row("Radius", r, 0.1...1000, precision: 1, unit: "px", scale: .power(3)) { .gaussianBlur(radius: $0) }
            case .boxBlur(let r):
                row("Radius", r, 1...999, unit: "px", scale: .power(3)) { .boxBlur(radius: $0) }
            case .motionBlur(let a, let d):
                row("Angle", a, -90...90, unit: "°") { .motionBlur(angle: $0, distance: d) }
                row("Distance", d, 1...2000, unit: "px", scale: .power(2.5)) { .motionBlur(angle: a, distance: $0) }
            case .radialBlur(let amount, let zoom, let c):
                row("Amount", amount, 1...100) { .radialBlur(amount: $0, zoom: zoom, center: c) }
                ChromaSegmented("Method", selection: Binding(get: { zoom }, set: { filter = .radialBlur(amount: amount, zoom: $0, center: c) }),
                                options: [(false, "Spin"), (true, "Zoom")])
                row("Center X", Float(c.x * 100), 0...100, unit: "%") { .radialBlur(amount: amount, zoom: zoom, center: CGPoint(x: CGFloat($0) / 100, y: c.y)) }
                row("Center Y", Float(c.y * 100), 0...100, unit: "%") { .radialBlur(amount: amount, zoom: zoom, center: CGPoint(x: c.x, y: CGFloat($0) / 100)) }
            case .surfaceBlur(let r, let t):
                row("Radius", r, 1...100, unit: "px") { .surfaceBlur(radius: $0, threshold: t) }
                row("Threshold", t, 2...255, unit: "levels") { .surfaceBlur(radius: r, threshold: $0) }
            case .unsharpMask(let a, let r, let t):
                row("Amount", a, 1...500, unit: "%") { .unsharpMask(amount: $0, radius: r, threshold: t) }
                row("Radius", r, 0.1...1000, precision: 1, unit: "px", scale: .power(3)) { .unsharpMask(amount: a, radius: $0, threshold: t) }
                row("Threshold", t, 0...255, unit: "levels") { .unsharpMask(amount: a, radius: r, threshold: $0) }
            case .addNoise(let a, let g, let m, let seed):
                row("Amount", a, 0...400, precision: 1, unit: "%") { .addNoise(amount: $0, gaussian: g, monochromatic: m, seed: seed) }
                ChromaSegmented("Distribution", selection: Binding(get: { g }, set: { filter = .addNoise(amount: a, gaussian: $0, monochromatic: m, seed: seed) }),
                                options: [(false, "Uniform"), (true, "Gaussian")])
                HStack {
                    Toggle("Monochromatic", isOn: Binding(get: { m }, set: { filter = .addNoise(amount: a, gaussian: g, monochromatic: $0, seed: seed) }))
                        .toggleStyle(.chroma)
                    Spacer()
                    Button("New Pattern") { filter = .addNoise(amount: a, gaussian: g, monochromatic: m, seed: UInt32.random(in: 1...UInt32.max)) }
                        .buttonStyle(ChromaButtonStyle(.ghost))
                }
            case .median(let r):
                row("Radius", r, 1...500, unit: "px", scale: .power(2)) { .median(radius: $0) }
            case .reduceNoise(let s, let p):
                row("Strength", s, 0...10) { .reduceNoise(strength: $0, preserveDetails: p) }
                row("Preserve details", p, 0...100, unit: "%") { .reduceNoise(strength: s, preserveDetails: $0) }
            case .mosaic(let c):
                row("Cell size", Float(c), 2...200, unit: "px", scale: .power(2)) { .mosaic(cellSize: Int($0.rounded())) }
            case .colorHalftone(let r):
                row("Max radius", r, 4...127, unit: "px") { .colorHalftone(maxRadius: $0) }
            case .emboss(let a, let h, let amt):
                row("Angle", a, -180...180, unit: "°") { .emboss(angle: $0, height: h, amount: amt) }
                row("Height", h, 1...100, unit: "px") { .emboss(angle: a, height: $0, amount: amt) }
                row("Amount", amt, 1...500, unit: "%") { .emboss(angle: a, height: h, amount: $0) }
            case .oilPaint(let s, let c):
                row("Stylization", s, 0.1...10, precision: 1) { .oilPaint(stylization: $0, cleanliness: c) }
                row("Cleanliness", c, 0...10, precision: 1) { .oilPaint(stylization: s, cleanliness: $0) }
            case .twirl(let a):
                row("Angle", a, -999...999, unit: "°") { .twirl(angle: $0) }
            case .pinch(let a):
                row("Amount", a, -100...100, unit: "%") { .pinch(amount: $0) }
            case .spherize(let a):
                row("Amount", a, -100...100, unit: "%") { .spherize(amount: $0) }
            case .ripple(let a, let s):
                row("Amount", a, -999...999, unit: "%") { .ripple(amount: $0, size: s) }
                ChromaSegmented("Size", selection: Binding(get: { Int(s.rounded()) }, set: { filter = .ripple(amount: a, size: Float($0)) }),
                                options: [(1, "Small"), (2, "Medium"), (3, "Large")])
            case .wave(let w, let a):
                row("Wavelength", w, 1...999, unit: "px") { .wave(wavelength: $0, amplitude: a) }
                row("Amplitude", a, 1...999, unit: "px") { .wave(wavelength: w, amplitude: $0) }
            case .vignette(let a, let m, let f):
                row("Amount", a, -100...100) { .vignette(amount: $0, midpoint: m, feather: f) }
                row("Midpoint", m, 0...100) { .vignette(amount: a, midpoint: $0, feather: f) }
                row("Feather", f, 0...100) { .vignette(amount: a, midpoint: m, feather: $0) }
            case .highPass(let r):
                row("Radius", r, 0.1...1000, precision: 1, unit: "px", scale: .power(3)) { .highPass(radius: $0) }
            case .minimum(let r):
                row("Radius", r, 1...500, unit: "px", scale: .power(2)) { .minimum(radius: $0) }
            case .maximum(let r):
                row("Radius", r, 1...500, unit: "px", scale: .power(2)) { .maximum(radius: $0) }
            case .offset(let dx, let dy, let wrap):
                row("Horizontal", Float(dx), Double(-canvas.width)...Double(canvas.width), unit: "px") { .offset(dx: Int($0.rounded()), dy: dy, wrap: wrap) }
                row("Vertical", Float(dy), Double(-canvas.height)...Double(canvas.height), unit: "px") { .offset(dx: dx, dy: Int($0.rounded()), wrap: wrap) }
                ChromaSegmented("Undefined areas", selection: Binding(get: { wrap }, set: { filter = .offset(dx: dx, dy: dy, wrap: $0) }),
                                options: [(true, "Wrap around"), (false, "Transparent")])
                    .help("Choose what fills the areas the image moves away from")
            case .sharpen, .findEdges, .solarize, .clouds:
                EmptyNote(text: "This filter has no settings.")
            }
        }
    }

    private func row(_ label: String, _ v: Float, _ range: ClosedRange<Double>, precision: Int = 0, unit: String = "",
                     scale: SliderScale = .linear, _ make: @escaping (Float) -> Filter) -> some View {
        NumericSliderRow(label: label, value: Binding(get: { Double(v) }, set: { filter = make(Float($0)) }),
                         range: range, precision: precision, unit: unit, scale: scale)
    }
}

// MARK: - Destructive adjustment dialog

struct AdjustmentDialog: View {
    var kind: AdjustmentKind
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var adjustment: Adjustment?
    @State private var source = AdjustmentSource(.activeLayer)
    @State private var preview = LayerPreview()
    @State private var problem: String?

    var body: some View {
        let current = adjustment ?? kind.defaultValue
        DialogFrame(title: kind.displayName, okDisabledReason: problem ?? preview.okDisabledReason,
                    width: kind == .curves || kind == .levels ? 420 : 380, onOK: ok, onCancel: cancel) {
            if let problem {
                InlineError(text: problem)
            } else {
                AdjustmentEditor(adjustment: Binding(get: { adjustment ?? current }, set: { adjustment = $0 }), source: source)
                    .disabled(preview.isCommitting)
                if let e = preview.error { InlineError(text: e) }
            }
        } accessory: {
            Toggle("Preview", isOn: Binding(get: { preview.isEnabled }, set: { on in preview.setEnabled(on, session, edit(current)) }))
                .toggleStyle(.chroma)
                .help("Preview on the canvas")
                .disabled(because: problem ?? preview.commitReason)
        }
        .onAppear {
            if adjustment == nil { adjustment = current }
            // The mode can change between the request and the sheet, when a running conversion finishes.
            problem = session.adjustmentReason(kind) ?? preview.begin(session)
            if problem == nil, kind.showsHistogram { source.refresh(session) }
            preview.update(session, delay: .zero, edit(current))
        }
        .onChange(of: adjustment) { _, a in if let a { preview.update(session, edit(a)) } }
        .onDisappear { preview.cancel(session) }
    }

    private func edit(_ a: Adjustment) -> LayerPreview.Edit {
        let engine = session.filterEngine
        let mode = session.document.colorMode
        let resolved = a.resolved(for: session.document.colorProfile)
        let pixelFormat = session.document.pixelFormat
        return LayerPreview.Edit(
            pixels: { try engine.applyDocumentAdjustment(resolved, to: &$0, canvas: $1, selection: $2,
                                                         mode: mode, pixelFormat: pixelFormat) },
            mask: { try engine.applyAdjustment(a, to: &$0, canvas: $1, selection: $2) },
            inks: { try $0.apply(a, bounds: IntRect(size: $1), selection: $2) }
        )
    }

    private func ok() {
        guard let a = adjustment else { return }
        preview.commit(session, name: kind.displayName, edit(a)) { close() }
    }
    private func cancel() { preview.cancel(session); close() }
}
