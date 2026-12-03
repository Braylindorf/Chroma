// Select ▸ Select and Mask…: global refinements (Smooth, Feather, Contrast, Shift Edge) with a live
// preview, sent to the selection, a layer mask or a new layer. The preview refines a copy of the selection no
// larger than the composite preview, so dragging a slider never touches the full-size mask.
import ChromaCore
import ChromaTools
import SwiftUI

struct SelectAndMaskDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var refinement = SelectAndMaskDialog.lastRefinement
    @State private var output = SelectAndMaskDialog.lastOutput
    @State private var view = SelectAndMaskDialog.lastView
    @State private var source: (mask: GrayBuffer, scale: Double)?
    @State private var maskImage: CGImage?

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

    // Preview mattes are image content, not chrome: a red overlay and black or white backdrops.
    private static let overlayTint = Color(nsColor: .systemRed).opacity(0.5)

    var body: some View {
        let doc = session.snapshot
        let sampler = CompositeSampler.for(session)
        let revision = CompositeRevision(session)
        let problem = session.selectAndMaskReason(output, in: doc)
        DialogFrame(title: "Select and Mask", okDisabledReason: problem, width: 440, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                if let problem { InlineError(text: problem) }
                ChromaMenuPicker(label: "View", selection: $view) {
                    ForEach(ViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                preview(composite: sampler.image)
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                    .accessibilityLabel("Refined selection preview, \(view.title)")
                Text("Global Refinements").font(Theme.textHeading).foregroundStyle(Theme.fg)
                NumericSliderRow(label: "Smooth", value: $refinement.smooth, range: 0...100, unit: "px")
                NumericSliderRow(label: "Feather", value: $refinement.feather, range: 0...250, precision: 1, unit: "px")
                NumericSliderRow(label: "Contrast", value: percent(\.contrast), range: 0...100, unit: "%")
                NumericSliderRow(label: "Shift Edge", value: percent(\.shiftEdge), range: -100...100, unit: "%")
                ChromaMenuPicker(label: "Output To", selection: $output) {
                    ForEach(SelectAndMaskOutput.allCases, id: \.self) { o in
                        Text(o.title).tag(o)
                    }
                }
                .help(session.selectAndMaskReason(output, in: doc) ?? "Where the refined selection goes")
            }
        } accessory: {
            Button("Reset") { refinement = SelectionRefinement() }
                .buttonStyle(ChromaButtonStyle(.secondary))
                .disabled(refinement.isIdentity)
                .help("Set every refinement back to zero")
        }
        .task(id: revision) { sampler.refresh(session, debounce: .zero) }
        .task(id: doc.selection?.revision) {
            guard let selection = doc.selection else { source = nil; maskImage = nil; return }
            let work = Task.detached(priority: .userInitiated) {
                SelectionOps.downsampledMask(selection, maxSide: CompositeSampler.previewSide)
            }
            let small = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { source = small }
        }
        .task(id: PreviewKey(refinement: refinement, ready: source != nil)) {
            guard let source else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            let refinement = refinement.scaled(by: source.scale)
            let work = Task.detached(priority: .userInitiated) {
                let refined = SelectionOps.refine(Selection(mask: source.mask), refinement)
                return ImageSampling.grayImage(refined.mask)
            }
            let image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { maskImage = image }
        }
        .onDisappear {
            Self.lastRefinement = refinement
            Self.lastOutput = output
            Self.lastView = view
        }
    }

    @ViewBuilder
    private func preview(composite: CGImage?) -> some View {
        ZStack {
            Rectangle().fill(Theme.stage)
            if let maskImage {
                let mask = Image(decorative: maskImage, scale: 1).resizable().aspectRatio(contentMode: .fit)
                switch view {
                case .blackAndWhite:
                    mask
                case .onBlack, .onWhite:
                    ZStack {
                        Rectangle().fill(view == .onBlack ? Color.black : Color.white)
                        compositeImage(composite).mask(mask.luminanceToAlpha())
                    }
                    .aspectRatio(CGFloat(maskImage.width) / CGFloat(max(1, maskImage.height)), contentMode: .fit)
                case .overlay:
                    ZStack {
                        compositeImage(composite)
                        Rectangle().fill(Self.overlayTint).mask(mask.colorInvert().luminanceToAlpha())
                    }
                    .aspectRatio(CGFloat(maskImage.width) / CGFloat(max(1, maskImage.height)), contentMode: .fit)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func compositeImage(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
        } else {
            Rectangle().fill(Theme.stage)
        }
    }

    private func percent(_ kp: WritableKeyPath<SelectionRefinement, Double>) -> Binding<Double> {
        Binding(get: { refinement[keyPath: kp] * 100 }, set: { refinement[keyPath: kp] = $0 / 100 })
    }

    private struct PreviewKey: Equatable {
        var refinement: SelectionRefinement
        var ready: Bool
    }

    private func ok() {
        guard session.selectAndMaskReason(output, in: session.document) == nil else { return }
        Self.lastRefinement = refinement
        Self.lastOutput = output
        Self.lastView = view
        session.applySelectAndMask(refinement, output: output)
        close()
    }
}
