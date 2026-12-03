import ChromaCore
import ChromaRender
import ChromaTools
import SwiftUI

struct SelectAndMaskDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var refinement = SelectAndMaskDialog.lastRefinement
    @State private var output = SelectAndMaskDialog.lastOutput
    @State private var view = SelectAndMaskDialog.lastView
    @State private var decontaminate = false
    @State private var amount = 100.0
    @State private var overlayOpacity = 50.0
    @State private var matteOpacity = 100.0
    @State private var showEdge = false
    @State private var brush = SelectAndMaskPreviewModel()
    @State private var source: Source?
    @State private var overview: Rendered?
    @State private var detail: Rendered?
    @State private var shown: Shown?
    @State private var previewProblem: String?
    @State private var applyProblem: String?
    @State private var applyTask: Task<Void, Never>?

    /// The last settings, remembered while the app runs.
    private static var lastRefinement = SelectionRefinement()
    private static var lastOutput = SelectAndMaskOutput.selection
    private static var lastView = ViewMode.overlay
    private static var lastDiameter: Double?

    private typealias ViewMode = SelectAndMaskStyle.Mode

    var body: some View {
        let doc = session.snapshot
        let inputKey = InputKey(revision: CompositeRevision(session), selection: doc.selection?.revision,
                                layer: output == .selection ? nil : doc.activeLayerID, composite: output == .selection)
        let outputProblem = session.selectAndMaskReason(output, in: doc)
        let edgeProblem = SelectAndMaskWork.edgeReason(output, in: doc)
        let colorProblem = SelectAndMaskWork.colorReason(output, in: doc) ?? outputProblem
        let usableRadius = edgeProblem == nil ? refinement.radius : 0
        let detects = edgeProblem == nil && (usableRadius > 0 || brush.strokes.contains { !$0.erases })
        let bandProblem = edgeProblem ?? (detects ? nil : "Set Radius above zero or paint with the brush to show the detection band.")
        let smartProblem = edgeProblem ?? (usableRadius > 0 ? nil : "Set Radius above zero first.")
        let colorAmount = decontaminate && colorProblem == nil ? amount / 100 : 0
        let busy = applyTask != nil
        let showsBand = showEdge && bandProblem == nil
        let settingsKey = SettingsKey(source: source?.key, refinement: refinement, radius: usableRadius, amount: colorAmount, band: showsBand)
        let pictureKey = PictureKey(settings: settingsKey, strokes: brush.strokesRevision)
        let style = SelectAndMaskStyle(mode: view, opacity: (view == .overlay ? overlayOpacity : matteOpacity) / 100, showsBand: showsBand)
        DialogFrame(title: "Select and Mask", okDisabledReason: busy ? "Refining the selection…" : outputProblem,
                    width: Self.width, onOK: { ok(radius: usableRadius, colorAmount: colorAmount) }, onCancel: cancel) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem = outputProblem ?? applyProblem ?? previewProblem { InlineError(text: problem) }
                HStack(alignment: .top, spacing: Theme.space5) {
                    VStack(spacing: Theme.space2) {
                        picture(size: doc.size, brushReason: edgeProblem, showsBand: showsBand)
                            .frame(width: Self.pictureWidth)
                            .frame(minHeight: Self.pictureHeight, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                        HStack(spacing: Theme.space2) {
                            SelectAndMaskBrushControls(model: brush, reason: edgeProblem)
                            Spacer(minLength: Theme.space3)
                            SelectAndMaskZoomControls(model: brush)
                        }
                    }
                    settings(outputProblem: outputProblem, edgeProblem: edgeProblem, bandProblem: bandProblem,
                             smartProblem: smartProblem, colorProblem: colorProblem)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(busy)
        } accessory: {
            if busy {
                ProgressView("Refining…").controlSize(.small)
            } else {
                Button("Reset") {
                    refinement = SelectionRefinement()
                    decontaminate = false
                    amount = 100
                    showEdge = false
                    overlayOpacity = 50
                    matteOpacity = 100
                    brush.clearStrokes()
                }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .help("Restore the default refinement and preview settings, and clear the brush strokes")
            }
        }
        .onAppear {
            // About a thirtieth of the picture, so the first stroke covers something at any document size.
            brush.diameter = Self.lastDiameter ?? max(10, (Double(max(doc.size.width, doc.size.height)) / 30).rounded())
        }
        .task(id: inputKey) {
            guard let selection = doc.selection, !selection.isEmpty else {
                source = nil
                overview = nil
                detail = nil
                previewProblem = nil
                return
            }
            let output = output
            await report {
                let pictures = try await SelectAndMaskPreviewModel.offMain {
                    try SelectAndMaskSource(doc, selection: selection, output: output)
                }
                if !Task.isCancelled { source = Source(key: inputKey, pictures: pictures, detail: SelectAndMaskDetail(pictures)) }
            }
        }
        .task(id: pictureKey) {
            guard let source, source.key == inputKey else { return }
            try? await Task.sleep(for: .milliseconds(40))
            let settings = pictureSettings(pictureKey)
            await report {
                let picture = try await SelectAndMaskPreviewModel.offMain { try source.pictures.overviewPicture(settings) }
                guard !Task.isCancelled else { return }
                overview = Rendered(key: pictureKey, picture: picture)
                // Strokes change little, so the sharper picture stays until the next one. Other settings can change all of it.
                if detail?.key.settings != settingsKey { detail = nil }
            }
        }
        .task(id: DetailKey(picture: pictureKey, request: brush.detailRequest)) {
            guard let source, source.key == inputKey, let request = brush.detailRequest else { return }
            guard 1 / Double(request.factor) > source.pictures.scale * 1.01 else { detail = nil; return }
            try? await Task.sleep(for: .milliseconds(40))
            let settings = pictureSettings(pictureKey)
            await report {
                let picture = try await source.detail.picture(request, settings)
                if !Task.isCancelled { detail = Rendered(key: pictureKey, picture: picture) }
            }
        }
        .task(id: ShownKey(overview: overview?.id, detail: detail?.id, style: style)) {
            let pictures = [overview, detail], overlay = NSColor.systemRed.cgColor
            await report {
                let images = try await SelectAndMaskPreviewModel.offMain {
                    try pictures.map { rendered in
                        try Task.checkCancellation()
                        return rendered.flatMap { rendered in
                            style.draw(rendered.picture, overlay: overlay).map {
                                SelectAndMaskShown(image: $0, area: rendered.picture.area, strokesRevision: rendered.key.strokes)
                            }
                        }
                    }
                }
                if !Task.isCancelled { shown = Shown(overview: images[0], detail: images[1]) }
            }
        }
        .onDisappear {
            applyTask?.cancel()
            Self.lastRefinement = refinement
            Self.lastOutput = output
            Self.lastView = view
            Self.lastDiameter = brush.diameter
        }
    }

    /// The sheet fits a 13-inch screen.
    private static let pictureWidth: CGFloat = 640
    private static let pictureHeight: CGFloat = 480
    private static let settingsWidth: CGFloat = 300
    private static let width = pictureWidth + settingsWidth + 3 * Theme.space5

    private func picture(size: IntSize, brushReason: String?, showsBand: Bool) -> some View {
        SelectAndMaskCanvasView(model: brush, documentSize: size, overview: shown?.overview, detail: shown?.detail,
                                label: showsBand ? "Edge detection band" : "Refined selection preview, \(view.title)", brushReason: brushReason)
            .overlay {
                if shown?.overview == nil, previewProblem == nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Preparing preview")
                }
            }
    }

    private func settings(outputProblem: String?, edgeProblem: String?, bandProblem: String?, smartProblem: String?,
                          colorProblem: String?) -> some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            ChromaMenuPicker(label: "View", selection: $view) {
                ForEach(ViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .help("Choose how to preview the refined selection")
            NumericSliderRow(label: "View Opacity", value: view == .overlay ? $overlayOpacity : $matteOpacity,
                             range: 0...100, unit: "%")
                .help(view == .blackAndWhite ? "Choose Overlay, On Black or On White." : "Set the opacity of the preview overlay or backdrop")
                .disabled(because: view == .blackAndWhite ? "Choose Overlay, On Black or On White." : nil)
            HStack {
                Toggle("Show Edge", isOn: $showEdge)
                    .help(bandProblem ?? "Show only the edge detection band")
                    .disabled(because: bandProblem)
                Spacer()
                Toggle("Smart Radius", isOn: $refinement.smartRadius)
                    .help(smartProblem ?? "Use a narrower band along hard edges")
                    .disabled(because: smartProblem)
            }
            NumericSliderRow(label: "Radius", value: $refinement.radius, range: 0...250, unit: "px")
                .help(edgeProblem ?? "Set how far from the selection edge to look for detail")
                .disabled(because: edgeProblem)
            Text("Global Refinements").font(Theme.textHeading).foregroundStyle(Theme.fg)
            NumericSliderRow(label: "Smooth", value: $refinement.smooth, range: 0...100, unit: "px")
            NumericSliderRow(label: "Feather", value: $refinement.feather, range: 0...250, precision: 1, unit: "px")
            NumericSliderRow(label: "Contrast", value: percent(\.contrast), range: 0...100, unit: "%")
            NumericSliderRow(label: "Shift Edge", value: percent(\.shiftEdge), range: -100...100, unit: "%")
            ChromaMenuPicker(label: "Output To", selection: $output) {
                ForEach(SelectAndMaskOutput.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .help(outputProblem ?? "Where the refined selection goes")
            Toggle("Decontaminate Colors", isOn: $decontaminate)
                .help(colorProblem ?? "Replace background color at partially selected edges")
                .disabled(because: colorProblem)
            let amountProblem = colorProblem ?? (decontaminate ? nil : "Turn on Decontaminate Colors first.")
            NumericSliderRow(label: "Amount", value: $amount, range: 0...100, unit: "%")
                .help(amountProblem ?? "Set how much foreground color replaces the old edge color")
                .disabled(because: amountProblem)
        }
        .frame(width: Self.settingsWidth)
    }

    /// Shows why a preview failed, until one succeeds.
    private func report(_ work: () async throws -> Void) async {
        do {
            try await work()
            if !Task.isCancelled { previewProblem = nil }
        } catch {
            if !Task.isCancelled { previewProblem = error.localizedDescription }
        }
    }

    private func pictureSettings(_ key: PictureKey) -> SelectAndMaskSettings {
        var refinement = key.settings.refinement
        refinement.radius = key.settings.radius
        return SelectAndMaskSettings(refinement: refinement, strokes: usableStrokes, colorAmount: key.settings.amount,
                                     showsBand: key.settings.band)
    }

    /// Strokes need the same image as Radius does.
    private var usableStrokes: SelectionEdgeStrokes {
        SelectionEdgeStrokes(SelectAndMaskWork.edgeReason(output, in: session.snapshot) == nil ? brush.strokes : [])
    }

    private func percent(_ kp: WritableKeyPath<SelectionRefinement, Double>) -> Binding<Double> {
        Binding(get: { refinement[keyPath: kp] * 100 }, set: { refinement[keyPath: kp] = $0 / 100 })
    }

    private struct InputKey: Equatable, Sendable {
        var revision: CompositeRevision
        var selection: UInt64?
        var layer: LayerID?
        var composite: Bool
    }

    private struct Source {
        let key: InputKey
        let pictures: SelectAndMaskSource
        let detail: SelectAndMaskDetail
    }

    private struct SettingsKey: Equatable, Sendable {
        var source: InputKey?
        var refinement: SelectionRefinement
        var radius: Double
        var amount: Double
        var band: Bool
    }

    private struct PictureKey: Equatable, Sendable {
        var settings: SettingsKey
        var strokes: Int
    }

    private struct DetailKey: Equatable {
        var picture: PictureKey
        var request: SelectAndMaskDetailRequest?
    }

    private struct Rendered: Sendable {
        let id = UUID()
        let key: PictureKey
        let picture: SelectAndMaskPicture
    }

    private struct ShownKey: Equatable {
        var overview: UUID?
        var detail: UUID?
        var style: SelectAndMaskStyle
    }

    private struct Shown {
        let overview: SelectAndMaskShown?
        let detail: SelectAndMaskShown?
    }

    private func cancel() {
        applyTask?.cancel()
        close()
    }

    private func ok(radius: Double, colorAmount: Double) {
        guard applyTask == nil else { return }
        applyProblem = nil
        var settings = refinement
        settings.radius = radius
        guard let work = session.startSelectAndMask(settings, strokes: usableStrokes, output: output, amount: colorAmount) else {
            applyProblem = session.statusMessage
            return
        }
        applyTask = Task {
            let applied = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            applyTask = nil
            if applied { close() } else { applyProblem = session.statusMessage }
        }
    }
}

/// The Refine Edge brush's size, and the way to start over.
struct SelectAndMaskBrushControls: View {
    @Bindable var model: SelectAndMaskPreviewModel
    let reason: String?

    var body: some View {
        let clearReason = reason ?? (model.strokes.isEmpty ? "There are no brush strokes." : nil)
        let range = SelectAndMaskPreviewModel.diameters
        let diameter = Binding { model.diameter } set: { model.diameter = $0.rounded() }
        HStack(spacing: Theme.space2) {
            Text("Refine Edge Brush").font(Theme.textLabel).foregroundStyle(Theme.fg).fixedSize()
            ChromaSlider(value: diameter, range: range, scale: .power(3), accessibilityName: "Brush Size").frame(width: 100)
            NumericField(value: diameter, range: range, unit: "px", accessibilityName: "Brush Size")
        }
        .help(reason ?? "Drag in the picture to widen the detection band. Hold Option to erase. [ and ] change the size.")
        .disabled(because: reason)
        Button("Clear Brush Strokes") { model.clearStrokes() }
            .buttonStyle(ChromaButtonStyle(.secondary))
            .fixedSize()
            .help(clearReason ?? "Remove every brush stroke. ⌘Z takes back one at a time.")
            .disabled(because: clearReason)
    }
}

private struct SelectAndMaskZoomControls: View {
    let model: SelectAndMaskPreviewModel

    var body: some View {
        let outReason = model.zoom <= model.fitZoom * 1.0001 ? "The whole picture is showing." : nil
        let inReason = model.zoom >= Viewport.maxZoom ? "Already at the largest zoom." : nil
        HStack(spacing: Theme.space1) {
            Button { model.canvas?.stepZoom(up: false) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(ChromaIconButtonStyle()).help("Zoom out").accessibilityLabel("Zoom out")
                .disabled(because: outReason)
            NumericField(value: Binding { model.zoom * 100 } set: { model.canvas?.setZoom($0 / 100) },
                         range: 1...Viewport.maxZoom * 200, precision: 1, unit: "%", width: 76, appliesWhileTyping: false,
                         accessibilityName: "Zoom")
                .help("Zoom in display pixels. Hold Space and drag to move the picture.")
            Button { model.canvas?.stepZoom(up: true) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(ChromaIconButtonStyle()).help("Zoom in").accessibilityLabel("Zoom in")
                .disabled(because: inReason)
        }
    }
}
