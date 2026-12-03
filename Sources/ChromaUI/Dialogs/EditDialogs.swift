// Edit ▸ Fill / Stroke, Select ▸ Modify / Color Range, and the Color Picker.
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

// MARK: - Fill

struct FillDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var contents: Contents
    @State private var custom = RGBA(r: 0.5, g: 0.5, b: 0.5)
    @State private var mode: LayerBlendMode = .normal
    @State private var opacity = 100.0
    @State private var preserve = false
    @State private var sampleAllLayers = false
    @State private var patternID: UUID?
    @State private var scale = 100.0
    private let store: PatternPresetStore

    enum Contents: String, CaseIterable { case foreground, background, color, black, gray, white, pattern, contentAware }

    init(contents: Contents = .foreground, store: PatternPresetStore = .shared) {
        _contents = State(wrappedValue: contents)
        _patternID = State(wrappedValue: store.selectedPattern?.id)
        self.store = store
    }

    private var chosenPattern: ChromaCore.Pattern? {
        store.patterns.first { $0.id == patternID && !$0.isEmpty }
            ?? store.patterns.first { !$0.isEmpty }
    }

    private func patternProblem(_ pattern: ChromaCore.Pattern?) -> String? {
        session.availability.patternFill ?? (pattern == nil ? "No pattern is available." : nil)
    }

    var body: some View {
        let availability = session.availability
        let usesInks = session.menuFacts.colorMode == .cmyk && session.paintTarget == .pixels
        let pattern = chosenPattern
        let patternProblem = patternProblem(pattern)
        let problem = switch contents {
        case .contentAware: ContentAwareTools.fillUnavailableReason(in: session.snapshot, target: session.paintTarget)
        case .pattern: patternProblem
        default: availability.solidFill
        }
        DialogFrame(title: "Fill", okDisabledReason: problem, width: 360, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                HStack {
                    ChromaMenuPicker(label: "Contents", selection: $contents) {
                        Text("Foreground color").tag(Contents.foreground)
                        Text("Background color").tag(Contents.background)
                        if !usesInks { Text("Color…").tag(Contents.color) }
                        Divider()
                        Text("Black").tag(Contents.black)
                        Text("50% gray").tag(Contents.gray)
                        Text("White").tag(Contents.white)
                        Divider()
                        Text("Pattern").tag(Contents.pattern)
                            .disabledMenuItem(because: patternProblem)
                        Text("Content-Aware").tag(Contents.contentAware)
                    }
                    // A paint color, like the foreground (gray documents turn it into a gray code when filling).
                    if contents == .color {
                        ColorWell(label: "Fill color", color: $custom)
                            .environment(\.documentColors, session.layerRows.document.profile.interface)
                    }
                }
                if contents == .pattern {
                    patternPicker(pattern)
                        .disabled(because: patternProblem)
                    NumericSliderRow(label: "Scale", value: $scale, range: 1...1000, unit: "%")
                        .help("Set the pattern's size as a percentage of its original size.")
                        .disabled(because: patternProblem)
                }
                if contents == .contentAware {
                    BlendingFields(mode: $mode, opacity: $opacity)
                        .disabled(because: problem)
                    let samplingProblem = problem ?? (session.paintTarget == .mask ? "Layer masks sample their own coverage." : nil)
                    Toggle("Sample All Layers", isOn: samplingProblem == nil ? $sampleAllLayers : .constant(false))
                        .toggleStyle(.chroma)
                        .help("Sample the visible composite and write to the active layer.")
                        .disabled(because: samplingProblem)
                } else {
                    if usesInks {
                        NumericSliderRow(label: "Opacity", value: $opacity, range: 0...100, unit: "%")
                    } else {
                        BlendingFields(mode: $mode, opacity: $opacity)
                            .disabled(because: problem)
                    }
                    let preserveProblem = problem ?? availability.preserveFillTransparency
                    Toggle("Preserve transparency", isOn: preserveProblem == nil ? $preserve : .constant(availability.locksTransparency))
                        .toggleStyle(.chroma)
                        .help("Keep the layer's existing pixel transparency.")
                        .disabled(because: preserveProblem)
                    if session.snapshot.selection == nil {
                        Text(session.paintTarget == .mask ? "No selection. Fills across the canvas." : "No selection: fills the whole layer.")
                            .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                }
            }
        }
    }

    private func patternPicker(_ pattern: ChromaCore.Pattern?) -> some View {
        let colors = session.layerRows.document.profile.interface.stored
        return LabeledContent {
            Menu {
                ForEach(store.patterns) { preset in
                    if !preset.isEmpty {
                        Button {
                            patternID = preset.id
                        } label: {
                            Label {
                                Text(preset.name)
                            } icon: {
                                if let thumbnail = store.thumbnail(for: preset, colors: colors) {
                                    Image(nsImage: NSImage(cgImage: thumbnail, size: NSSize(width: 18, height: 18)))
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: Theme.space2) {
                    if let pattern, let thumbnail = store.thumbnail(for: pattern, colors: colors) {
                        Image(decorative: thumbnail, scale: 1)
                            .resizable()
                            .frame(width: 24, height: 24)
                    }
                    Text(pattern?.name ?? "No pattern").lineLimit(1)
                }
            }
            .accessibilityLabel("Pattern")
            .accessibilityValue(pattern?.name ?? "No pattern")
            .help("Choose a pattern to fill with.")
        } label: {
            Text("Pattern").font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
    }

    static func applyInkFill(_ contents: Contents, to session: EditorSession, opacity: Float, preserve: Bool) {
        guard let format = session.document.inkFormat else { return }
        let target = CanvasGestureInput(tool: .paintBucket, format: format, context: session)
        let recipe = session.paintInk(format: format, background: contents == .background)
        session.afterPendingToolEdits {
            let sample: CMYKSample
            switch contents {
            case .foreground, .background: sample = recipe.resolved()
            case .black: sample = .black(format)
            case .white: sample = .paper(format)
            case .gray: sample = CMYKSample(ink: SIMD4(0, 0, 0, format.maximum / 2 + 1), alpha: format.maximum)
            case .color, .pattern, .contentAware: return
            }
            session.fillInks(sample, destination: target, opacity: opacity, preserveTransparency: preserve)
        }
    }

    private func ok() {
        if contents == .contentAware {
            if let reason = ContentAwareTools.fillUnavailableReason(in: session.document, target: session.paintTarget) {
                session.showMessage(reason)
                return
            }
            close()
            session.fillSelectionContentAware(sampleAllLayers: sampleAllLayers, opacity: Float(opacity / 100), blendMode: mode)
            return
        }
        if contents == .pattern {
            let pattern = chosenPattern
            if let reason = patternProblem(pattern) { session.showMessage(reason); return }
            guard let pattern else { return }
            session.fillSelection(with: pattern, scale: scale, opacity: Float(opacity / 100), blendMode: mode,
                                  preserveTransparency: preserve)
            close()
            return
        }
        if let reason = session.availability.solidFill { session.showMessage(reason); return }
        if session.document.inkFormat != nil, session.paintTarget == .pixels {
            Self.applyInkFill(contents, to: session, opacity: Float(opacity / 100), preserve: preserve)
            close()
            return
        }
        let color: RGBA = switch contents {
        case .foreground: app.foregroundColor
        case .background: app.backgroundColor
        case .color: custom
        case .black: .black
        case .gray: RGBA(white: 0.5)
        case .white: .white
        case .pattern, .contentAware: .clear
        }
        session.fillSelection(with: session.document.grayCodeFromInterface(color), opacity: Float(opacity / 100), blendMode: mode, preserveTransparency: preserve)
        close()
    }
}

/// Mode + opacity rows shared by Fill and Stroke.
private struct BlendingFields: View {
    @Binding var mode: LayerBlendMode
    @Binding var opacity: Double
    var body: some View {
        HStack {
            Text("Mode").font(Theme.textLabel).foregroundStyle(Theme.muted)
            BlendModePicker(mode: $mode)
        }
        NumericSliderRow(label: "Opacity", value: $opacity, range: 0...100, unit: "%")
            .help("Set how strongly the fill or stroke affects the target.")
    }
}

// MARK: - Stroke

struct StrokeDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var width = 1.0
    @State private var color: RGBA?
    @State private var location: StrokeLocation = .center
    @State private var mode: LayerBlendMode = .normal
    @State private var opacity = 100.0

    var body: some View {
        let problem = session.availability.stroke ?? (session.paintTarget == .pixels ? session.pixelEditProblem : nil)
        DialogFrame(title: "Stroke", okDisabledReason: problem, width: 360, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                NumericSliderRow(label: "Width", value: $width, range: 1...250, unit: "px", scale: .power(2))
                ColorWellRow(label: "Color", color: Binding(get: { color ?? app.foregroundColor }, set: { color = $0 }))
                    .environment(\.documentColors, session.layerRows.document.profile.interface)
                Text("Location").font(Theme.textLabel).foregroundStyle(Theme.muted)
                ChromaSegmented("Location", selection: $location, options: [(.inside, "Inside"), (.center, "Center"), (.outside, "Outside")])
                BlendingFields(mode: $mode, opacity: $opacity)
            }
        }
    }

    private func ok() {
        session.strokeSelection(width: Int(width), color: session.document.grayCodeFromInterface(color ?? app.foregroundColor), location: location,
                                blendMode: mode, opacity: Float(opacity / 100))
        close()
    }
}

// MARK: - Modify Selection

struct ModifySelectionDialog: View {
    var kind: SelectionModifyKind
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var amount: Double?

    private var title: String {
        switch kind {
        case .expand: "Expand Selection"; case .contract: "Contract Selection"; case .border: "Border Selection"
        case .smooth: "Smooth Selection"; case .feather: "Feather Selection"
        }
    }
    private var label: String {
        switch kind { case .expand: "Expand by"; case .contract: "Contract by"; case .border: "Width"; case .smooth: "Sample radius"; case .feather: "Feather radius" }
    }
    private var range: ClosedRange<Double> { kind == .feather ? 0.1...1000 : (kind == .border ? 1...200 : 1...500) }
    private var defaultAmount: Double { kind == .feather ? 2 : (kind == .border ? 4 : 2) }

    var body: some View {
        let problem = session.snapshot.selection == nil ? "Make a selection first." : nil
        DialogFrame(title: title, okDisabledReason: problem, width: 320, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                LabeledNumberField(label: label, value: Binding(get: { amount ?? defaultAmount }, set: { amount = $0 }),
                                   range: range, precision: kind == .feather ? 1 : 0, unit: "px", width: 90)
            }
        }
    }

    private func ok() {
        guard let sel = session.document.selection else { return }
        let a = amount ?? defaultAmount
        let out: Selection = switch kind {
        case .expand: SelectionOps.expand(sel, by: Int(a))
        case .contract: SelectionOps.contract(sel, by: Int(a))
        case .border: SelectionOps.border(sel, width: Int(a))
        case .smooth: SelectionOps.smooth(sel, radius: Int(a))
        case .feather: SelectionOps.feather(sel, radius: a)
        }
        session.setSelection(out, name: title)
        close()
    }
}

// MARK: - Color Range

/// The exact composite Color Range previews from: being read, read, or why it couldn't be.
@Observable
final class ExactCompositeRead {
    private(set) var raster: RasterContent?
    private(set) var problem: String?

    /// Reads `area` off the main actor. A cancelled read leaves the state to the read that replaced it.
    func read(_ area: IntRect, from source: @escaping @Sendable (IntRect) throws -> RasterContent) async {
        raster = nil
        problem = nil
        let work = Task.detached { try source(area) }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let composite): raster = composite
        case .failure(let error): problem = "Couldn’t sample the composite: \(error)"
        }
    }
}

struct ColorRangeDialog: View {
    /// Replaces the sampler's own read of the composite.
    var read: CompositeSampler.Read?
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var useForeground = true
    @State private var custom = RGBA(r: 1, g: 0, b: 0)
    @State private var fuzziness = 40.0
    @State private var previewImage: CGImage?
    @State private var exactRead = ExactCompositeRead()

    var body: some View {
        let sampler = CompositeSampler.for(session)
        let color = useForeground ? app.foregroundColor : custom
        let exact = session.menuFacts.exact16Reason != nil
        let revision = CompositeRevision(session)
        let colors = session.layerRows.document.profile.interface
        let problem = session.inkReason(.colorSelection) ?? (exact ? exactRead.problem : sampler.problem)
        DialogFrame(title: "Color Range", okDisabledReason: problem, width: 380, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                HStack {
                    ChromaSegmented("Color", selection: $useForeground, options: [(true, "Foreground"), (false, "Custom")])
                    if useForeground {
                        ColorChip(app.foregroundColor, colors: colors).frame(width: 40, height: 22).accessibilityLabel("Foreground color")
                    } else {
                        ColorWell(label: "Color to select", color: $custom).environment(\.documentColors, colors)
                    }
                }
                NumericSliderRow(label: "Fuzziness", value: $fuzziness, range: 0...200)
                Group {
                    if let problem {
                        InlineError(text: problem).padding(Theme.space3)
                    } else {
                        ZStack {
                            if let previewImage {
                                Image(decorative: previewImage, scale: 1).resizable().aspectRatio(contentMode: .fit)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Selection preview: white is selected")
                    }
                }
                .frame(height: 180)
                .background(Theme.stage)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            }
        }
        .task(id: revision) {
            if exact {
                if let source = session.exactCompositeSource() { await exactRead.read(session.document.bounds, from: source) }
            } else {
                sampler.refresh(session, debounce: .zero, read: read)
            }
        }
        .task(id: PreviewKey(color: color, fuzz: fuzziness, ready: exact ? exactRead.raster != nil : sampler.preview != nil, revision: revision)) {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let sel: Selection
            let deviceColor = session.document.grayCodeFromInterface(color)
            if exact {
                guard let raster = exactRead.raster else { return }
                let size = session.snapshot.size
                let step = max(1, (max(size.width, size.height) + 511) / 512)
                sel = SelectionOps.colorRange(raster: raster, canvas: size, color: deviceColor, fuzziness: fuzziness, step: step)
            } else {
                guard let img = sampler.preview else { return }
                sel = SelectionOps.colorRange(image: img, color: deviceColor, fuzziness: fuzziness)
            }
            previewImage = ImageSampling.grayImage(sel.mask)
        }
    }

    private struct PreviewKey: Equatable {
        var color: RGBA
        var fuzz: Double
        var ready: Bool
        var revision: CompositeRevision
    }

    private func ok() {
        guard session.selectColorRange(useForeground ? app.foregroundColor : custom, fuzziness: fuzziness) else { return }
        close()
    }
}

// MARK: - Color Picker

struct ColorPickerDialog: View {
    var target: ColorTarget
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(\.closeDialog) private var close
    @State private var color: RGBA?

    var body: some View {
        let original = target == .foreground ? app.foregroundColor : app.backgroundColor
        let binding = Binding<RGBA>(get: { color ?? original }, set: { color = $0 })
        // The square and chips show the color the document will get, as its canvas shows it.
        let interface = session?.layerRows.document.profile.interface ?? .sRGB
        DialogFrame(title: target == .foreground ? "Foreground Color" : "Background Color", width: 560,
                    onOK: { ok(binding.wrappedValue) }, onCancel: { close() }) {
            HStack(alignment: .top, spacing: Theme.space4) {
                HSBPicker(color: binding, showsAlpha: false, squareHeight: 240)
                    .environment(\.documentColors, interface)
                    .frame(width: 240)
                VStack(alignment: .leading, spacing: Theme.space3) {
                    HStack(alignment: .top, spacing: Theme.space2) {
                    VStack(spacing: 0) {
                        Rectangle().fill(interface.opaquePreview(binding.wrappedValue)).frame(height: 36)
                        Rectangle().fill(interface.opaquePreview(original)).frame(height: 36)
                            .onTapGesture { color = original }
                            .help("Click to go back to the current color")
                    }
                    .frame(width: 72)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("New").frame(height: 36)
                        Text("Current").frame(height: 36)
                    }
                    .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                    .accessibilityElement()
                    .accessibilityLabel("New color \(binding.wrappedValue.hex), current color \(original.hex)")
                    ColorFields(color: binding)
                    Button("Add to Swatches") { app.swatches.append(interface.toSwatch(binding.wrappedValue)) }
                        .buttonStyle(ChromaButtonStyle())
                }
            }
        }
    }

    private func ok(_ c: RGBA) {
        if target == .foreground { app.foregroundColor = c } else { app.backgroundColor = c }
        close()
    }
}
