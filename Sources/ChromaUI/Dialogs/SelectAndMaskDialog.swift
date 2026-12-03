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
    @State private var input: PreviewInput?
    @State private var preview: Preview?
    @State private var previewProblem: String?
    @State private var applyProblem: String?
    @State private var applyTask: Task<Void, Never>?

    /// The last settings, remembered while the app runs.
    private static var lastRefinement = SelectionRefinement()
    private static var lastOutput = SelectAndMaskOutput.selection
    private static var lastView = ViewMode.overlay

    enum ViewMode: String, CaseIterable, Hashable {
        case overlay, onBlack, onWhite, blackAndWhite
        var title: String {
            switch self {
            case .overlay: "Overlay"
            case .onBlack: "On Black"
            case .onWhite: "On White"
            case .blackAndWhite: "Black & White"
            }
        }
    }

    var body: some View {
        let doc = session.snapshot
        let inputKey = InputKey(revision: CompositeRevision(session), selection: doc.selection?.revision,
                                layer: output == .selection ? nil : doc.activeLayerID, composite: output == .selection)
        let outputProblem = session.selectAndMaskReason(output, in: doc)
        let edgeProblem = SelectAndMaskWork.edgeReason(output, in: doc)
        let colorProblem = SelectAndMaskWork.colorReason(output, in: doc) ?? outputProblem
        let usableRadius = edgeProblem == nil ? refinement.radius : 0
        let bandProblem = edgeProblem ?? (usableRadius > 0 ? nil : "Set Radius above zero to show the detection band.")
        let smartProblem = edgeProblem ?? (usableRadius > 0 ? nil : "Set Radius above zero first.")
        let colorAmount = decontaminate && colorProblem == nil ? amount / 100 : 0
        let busy = applyTask != nil
        DialogFrame(title: "Select and Mask", okDisabledReason: busy ? "Refining the selection…" : outputProblem,
                    width: 440, onOK: { ok(radius: usableRadius, colorAmount: colorAmount) }, onCancel: cancel) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem = outputProblem ?? applyProblem ?? previewProblem { InlineError(text: problem) }
                ChromaMenuPicker(label: "View", selection: $view) {
                    ForEach(ViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help("Choose how to preview the refined selection")
                previewImage(showBand: showEdge && bandProblem == nil)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                    .accessibilityLabel(showEdge && bandProblem == nil ? "Edge detection band" : "Refined selection preview, \(view.title)")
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
                }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .help("Restore the default refinement and preview settings")
            }
        }
        .task(id: inputKey) {
            guard let selection = doc.selection, !selection.isEmpty else {
                input = nil
                preview = nil
                previewProblem = nil
                return
            }
            previewProblem = nil
            let output = output
            let work = Task.detached(priority: .userInitiated) {
                let small = SelectionOps.downsampledMask(selection, maxSide: CompositeSampler.previewSide)
                try Task.checkCancellation()
                let guide = SelectAndMaskWork.guideDocument(doc, output: output)
                let sample = try Compositor().foregroundAnalysisImage(guide, in: guide.bounds, maxDimension: CompositeSampler.previewSide)
                let mask = Selection(mask: small.mask)
                // The analysis reader can align native ink previews to a padded sampling rectangle.
                let region = IntRect(x: Int((Double(sample.region.x) * small.scale).rounded()),
                                     y: Int((Double(sample.region.y) * small.scale).rounded()),
                                     width: max(1, Int((Double(sample.region.width) * small.scale).rounded())),
                                     height: max(1, Int((Double(sample.region.height) * small.scale).rounded())))
                let image = try SelectionOps.decontaminatedPreview(sample.image, region: region, selection: mask,
                                                                  refinement: SelectionRefinement(), amount: 0)
                return PreviewInput(key: inputKey, selection: mask, scale: small.scale, image: image)
            }
            do {
                let next = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                if !Task.isCancelled { input = next }
            } catch {
                if !Task.isCancelled { previewProblem = error.localizedDescription }
            }
        }
        .task(id: PreviewKey(source: input?.key, refinement: refinement, radius: usableRadius,
                             amount: colorAmount, band: showEdge && bandProblem == nil)) {
            guard let input, input.key == inputKey else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            var settings = refinement
            settings.radius = usableRadius
            let settingsAtScale = settings.scaled(by: input.scale)
            let band = showEdge && bandProblem == nil
            let work = Task.detached(priority: .userInitiated) {
                let canvas = input.selection.mask.bounds
                let result = try SelectionOps.refine(input.selection, settingsAtScale, guide: { _ in (input.image, canvas) },
                                                     showEdge: band)
                let image = try SelectionOps.decontaminatedPreview(input.image, region: canvas, selection: result.selection,
                                                                  refinement: settingsAtScale, amount: colorAmount)
                return Preview(image: image, mask: ImageSampling.grayImage(result.selection.mask),
                               band: result.band.flatMap(ImageSampling.grayImage))
            }
            do {
                let next = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                if !Task.isCancelled {
                    preview = next
                    previewProblem = nil
                }
            } catch {
                if !Task.isCancelled { previewProblem = error.localizedDescription }
            }
        }
        .onDisappear {
            applyTask?.cancel()
            Self.lastRefinement = refinement
            Self.lastOutput = output
            Self.lastView = view
        }
    }

    @ViewBuilder
    private func previewImage(showBand: Bool) -> some View {
        ZStack {
            Rectangle().fill(Theme.stage)
            if let preview, let maskImage = showBand ? preview.band : preview.mask {
                let mask = Image(decorative: maskImage, scale: 1).resizable().aspectRatio(contentMode: .fit)
                let photo = Image(decorative: preview.image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                if showBand || view == .blackAndWhite {
                    mask
                } else {
                    ZStack {
                        photo
                        if view == .overlay {
                            Rectangle().fill(Color(nsColor: .systemRed).opacity(overlayOpacity / 100))
                                .mask(mask.colorInvert().luminanceToAlpha())
                        } else {
                            ZStack {
                                Rectangle().fill(view == .onBlack ? Color.black : Color.white)
                                photo.mask(mask.luminanceToAlpha())
                            }
                            .opacity(matteOpacity / 100)
                        }
                    }
                    .aspectRatio(CGFloat(maskImage.width) / CGFloat(maskImage.height), contentMode: .fit)
                }
            } else if previewProblem == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Preparing preview")
            }
        }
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

    private struct PreviewKey: Equatable {
        var source: InputKey?
        var refinement: SelectionRefinement
        var radius: Double
        var amount: Double
        var band: Bool
    }

    private struct PreviewInput: Sendable {
        let key: InputKey
        let selection: Selection
        let scale: Double
        let image: CGImage
    }

    private struct Preview: Sendable {
        let image: CGImage
        let mask: CGImage?
        let band: CGImage?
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
        guard let work = session.startSelectAndMask(settings, output: output, amount: colorAmount) else {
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
