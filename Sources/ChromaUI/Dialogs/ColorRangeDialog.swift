// Select ▸ Color Range: colors picked on the canvas or in the dialog, and the selection they make.
import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
import Observation
import SwiftUI

/// The image Color Range compares colors with: being read, read, or why it couldn't be.
@Observable
final class ColorRangeRead {
    private(set) var image: ColorRangeImage?
    private(set) var problem: String?
    /// Counts the reads begun, so a result can be matched with the image it came from.
    private(set) var count = 0

    /// Reads off the main actor. A cancelled read leaves the state to the read that replaced it.
    func read(from source: @escaping @Sendable () throws -> ColorRangeImage) async {
        image = nil
        problem = nil
        count += 1
        let work = Task.detached(priority: .userInitiated) { try source() }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let image): self.image = image
        case .failure(let error): problem = "Couldn’t sample the composite: \(error)"
        }
    }
}

/// The settings of an open Color Range dialog, the eyedroppers, and the previews of the result.
@Observable
final class ColorRangeModel {
    enum Source { case foreground, custom, sampled }
    /// What a click does with its color.
    enum Pick: CaseIterable { case replace, add, remove }

    var source = Source.foreground
    var custom = RGBA(r: 1, g: 0, b: 0)
    var fuzziness = 40.0
    var inverted = false
    /// How the canvas shows the result. The next dialog opens with it.
    var style = ColorRangeModel.lastStyle {
        didSet { Self.lastStyle = style }
    }
    let read = ColorRangeRead()
    /// Remembered while the app runs.
    static var lastStyle = SelectionPreview.Style.none
    private(set) var samples = ColorRangeSamples()
    /// The small picture of the result in the dialog.
    private(set) var thumbnail: CGImage?
    /// The eyedropper that is on.
    private(set) var picking: Pick?
    /// Presses made before the image was read.
    private var waitingPresses: [Press] = []

    private struct Press {
        var pixel: IntPoint
        var pick: Pick
        var gesture: Int
        var isFirst: Bool
    }
    @ObservationIgnored private var picker: CanvasPicker?
    @ObservationIgnored private var press: Press?
    @ObservationIgnored private var gestures = 0
    /// The last drag that replaced the colors. What else it passes over is added.
    @ObservationIgnored private var replacedBy = 0

    @ObservationIgnored private var waiting: Request?
    @ObservationIgnored private var working: Task<Void, Never>?
    @ObservationIgnored private var shown: SelectionPreview?
    @ObservationIgnored private var isOpen = true

    /// Why the settings don't make a selection.
    var problem: String? {
        if let problem = read.problem { return problem }
        if !waitingPresses.isEmpty { return "The image is still being read." }
        return source == .sampled && samples.added.isEmpty ? "Add a color with an eyedropper first." : nil
    }

    func open() { isOpen = true }

    /// The dialog went away, or is about to.
    func close(_ session: EditorSession) {
        isOpen = false
        picker?.end()
        waiting = nil
        waitingPresses = []
        press = nil
        if let shown, session.selectionPreview === shown { session.selectionPreview = nil }
        shown = nil
    }

    func readImage(_ session: EditorSession, _ replacement: (@Sendable (ChromaCore.Document) throws -> ColorRangeImage)?) async {
        let source = session.colorRangeSource()
        let document = session.document
        await read.read { try replacement?(document) ?? source() }
        guard !Task.isCancelled else { return }
        if read.image == nil { waitingPresses = [] } else { takePresses(session) }
    }

    /// The colors chosen now, as the document's own codes.
    func colors(in session: EditorSession) -> ColorRangeSamples {
        switch source {
        case .foreground: ColorRangeSamples(session.document.grayCodeFromInterface(session.app.foregroundColor))
        case .custom: ColorRangeSamples(session.document.grayCodeFromInterface(custom))
        case .sampled: samples
        }
    }

    // MARK: Picking

    var isPressed: Bool { press != nil }

    /// Turns an eyedropper on, or off when it is on.
    func togglePicker(_ pick: Pick, in session: EditorSession) {
        let wasOn = picking == pick
        picker?.end()
        guard !wasOn else { return }
        picker = CanvasPicker(on: session) { [weak self, weak session] event in
            guard let self, let session else { return }
            sample(event.phase, at: event.pixel, event.modifiers, in: session)
        } onEnd: { [weak self] in
            self?.picker = nil
            self?.picking = nil
            self?.press = nil
        }
        picking = pick
    }

    /// A press or drag on the canvas or on the dialog's picture. Its first moment decides what the whole drag does.
    func sample(_ phase: CanvasPicker.Event.Phase, at pixel: IntPoint, _ modifiers: ToolModifiers, in session: EditorSession) {
        switch phase {
        case .began:
            gestures += 1
            var pick = picking ?? .replace
            if pick == .replace { pick = modifiers.contains(.shift) ? .add : modifiers.contains(.option) ? .remove : .replace }
            press = Press(pixel: pixel, pick: pick, gesture: gestures, isFirst: true)
        case .moved:
            guard press != nil, press?.pixel != pixel else { return }
            press?.pixel = pixel
            press?.isFirst = false
        case .ended:
            press = nil
        }
        guard let press, phase != .ended else { return }
        guard session.document.bounds.contains(pixel) else {
            if press.isFirst { session.showMessage("Click inside the image to pick a color.") }
            return
        }
        waitingPresses.append(press)
        takePresses(session)
    }

    private func takePresses(_ session: EditorSession) {
        guard let image = read.image, !waitingPresses.isEmpty else { return }
        let presses = waitingPresses
        waitingPresses = []
        let sampleSize = session.options.paint.eyedropperSampleSize
        for press in presses {
            guard let color = image.color(at: press.pixel, sampleSize: sampleSize) else {
                if press.isFirst { session.showMessage("That pixel is transparent. Click one with color.") }
                continue
            }
            var new = colors(in: session)
            switch press.pick {
            case .replace where replacedBy != press.gesture:
                replacedBy = press.gesture
                new = ColorRangeSamples(color)
            case .replace, .add: new.add(color)
            case .remove: new.remove(color)
            }
            samples = new
            source = .sampled
        }
    }

    // MARK: Previews

    nonisolated private struct Request: Sendable {
        var image: ColorRangeImage
        var read: Int
        var samples: ColorRangeSamples
        var fuzziness: Double
        var inverted: Bool
        var style: SelectionPreview.Style

        func run() -> (thumbnail: CGImage?, canvas: SelectionPreview?) {
            let selection = image.selection(samples, fuzziness: fuzziness, inverted: inverted)
            let small = SelectionOps.downsampledMask(selection, maxSide: CompositeSampler.previewSide).mask
            return (ImageSampling.grayImage(small), SelectionPreview(selection, style: style))
        }
    }

    /// Makes the previews again off the main actor, one at a time. During a drag each finished result shows and the
    /// next one starts from the newest settings, so the settings passed over in between are never worked out.
    func refresh(_ session: EditorSession) {
        guard isOpen, let image = read.image else { return }
        waiting = Request(image: image, read: read.count, samples: colors(in: session), fuzziness: fuzziness,
                          inverted: inverted, style: style)
        if style == .none { show(nil, in: session) }
        guard working == nil else { return }
        let dialog = session.activeDialog?.id
        working = Task { [weak self, weak session] in
            while let request = self?.waiting {
                self?.waiting = nil
                let result = await Task.detached(priority: .userInitiated) { request.run() }.value
                guard let self, let session, isOpen, session.activeDialog?.id == dialog else { break }
                guard request.read == read.count else { continue }
                thumbnail = result.thumbnail
                if request.style == style { show(result.canvas, in: session) }
            }
            self?.working = nil
        }
    }

    /// A canvas out of its window shows no preview, also when a result was on its way as the window closed.
    private func show(_ preview: SelectionPreview?, in session: EditorSession) {
        let preview = (session.canvasHost as? NSView)?.window == nil ? nil : preview
        guard preview !== session.selectionPreview else { return }
        shown = preview
        session.selectionPreview = preview
    }
}

struct ColorRangeDialog: View {
    /// Replaces the session's own read of the composite.
    var read: (@Sendable (ChromaCore.Document) throws -> ColorRangeImage)?
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @Environment(\.closeDialog) private var close
    @State private var model = ColorRangeModel()

    var body: some View {
        @Bindable var model = model
        let revision = CompositeRevision(session)
        let colors = session.layerRows.document.profile.interface
        // Without an image there is nothing to pick from or preview.
        let unreadable = session.inkReason(.colorSelection) ?? model.read.problem
        DialogFrame(title: "Color Range", okDisabledReason: unreadable ?? model.problem, width: 380, onOK: ok, onCancel: cancel) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                HStack {
                    ChromaSegmented("Color", selection: $model.source,
                                    options: [(.foreground, "Foreground"), (.custom, "Custom"), (.sampled, "Sampled")])
                        .help("Choose where the colors to select come from")
                    switch model.source {
                    case .foreground:
                        ColorChip(app.foregroundColor, colors: colors).frame(width: 40, height: 22).accessibilityLabel("Foreground color")
                    case .custom:
                        ColorWell(label: "Color to select", color: $model.custom).environment(\.documentColors, colors)
                    case .sampled:
                        // The size of the chip, so the buttons stay put while there is no color yet.
                        ZStack {
                            if let color = model.samples.added.last { ColorChip(color, colors: colors.stored) }
                        }
                        .frame(width: 40, height: 22)
                        .accessibilityElement().accessibilityLabel("Last color added")
                        .accessibilityValue(model.samples.added.last.map(colorDescription) ?? "None")
                    }
                }
                HStack(spacing: Theme.space1) {
                    ForEach(ColorRangeModel.Pick.allCases, id: \.self) { eyedropper($0, unreadable) }
                    if model.source == .sampled {
                        Text(model.samples.summary).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .padding(.leading, Theme.space1)
                    }
                    Spacer(minLength: Theme.space2)
                    Toggle("Invert", isOn: $model.inverted)
                        .help("Select everything except these colors")
                }
                NumericSliderRow(label: "Fuzziness", value: $model.fuzziness, range: 0...200)
                Group {
                    if let unreadable {
                        InlineError(text: unreadable).padding(Theme.space3)
                    } else {
                        picture
                    }
                }
                .frame(height: 180)
                .background(Theme.stage)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                ChromaMenuPicker(label: "Canvas preview", selection: $model.style) {
                    ForEach(SelectionPreview.Style.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help("Show the result on the canvas until the dialog closes")
                .disabled(because: unreadable)
            }
        }
        .task(id: revision) {
            guard session.inkReason(.colorSelection) == nil else { return }
            await model.readImage(session, read)
        }
        .onChange(of: PreviewKey(source: model.source, samples: model.samples, color: model.source == .custom ? model.custom : app.foregroundColor,
                                 fuzziness: model.fuzziness, inverted: model.inverted, style: model.style,
                                 read: model.read.image == nil ? nil : model.read.count)) {
            model.refresh(session)
        }
        .onAppear {
            model.open()
            model.refresh(session)
        }
        .onDisappear { model.close(session) }
    }

    private struct PreviewKey: Equatable {
        var source: ColorRangeModel.Source
        var samples: ColorRangeSamples
        var color: RGBA
        var fuzziness: Double
        var inverted: Bool
        var style: SelectionPreview.Style
        var read: Int?
    }

    private var picture: some View {
        let label = Text("Selection preview: white is selected")
        return ZStack {
            if let thumbnail = model.thumbnail {
                Image(thumbnail, scale: 1, label: label).resizable().aspectRatio(contentMode: .fit)
                    .overlay { GeometryReader { area in Color.clear.contentShape(Rectangle()).gesture(sampling(in: area.size)) } }
                    .help("Click or drag to sample the image here. Shift adds and Option removes.")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(label)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Presses on the picture pick from the same place in the image as presses on the canvas.
    private func sampling(in area: CGSize) -> some Gesture {
        func pixel(_ point: CGPoint) -> IntPoint {
            let size = session.document.size
            return CGPoint(x: point.x / area.width * Double(size.width), y: point.y / area.height * Double(size.height)).intPoint
        }
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                let modifiers = CanvasNSView.modifiers(NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags)
                if !model.isPressed { model.sample(.began, at: pixel(value.startLocation), modifiers, in: session) }
                model.sample(.moved, at: pixel(value.location), modifiers, in: session)
            }
            .onEnded { model.sample(.ended, at: pixel($0.location), [], in: session) }
    }

    private func eyedropper(_ pick: ColorRangeModel.Pick, _ problem: String?) -> some View {
        let isOn = model.picking == pick
        return Button { model.togglePicker(pick, in: session) } label: {
            Image(systemName: "eyedropper")
                .overlay(alignment: .bottomTrailing) {
                    if let badge = pick.badge { Image(systemName: badge).font(.system(size: 8, weight: .bold)).offset(x: 4, y: 2) }
                }
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: isOn))
        .help(problem ?? pick.help)
        .disabled(because: problem)
        .accessibilityLabel(pick.label)
        .accessibilityValue(isOn ? "On" : "Off")
    }

    private func ok() {
        guard session.selectColorRange(model.colors(in: session), fuzziness: model.fuzziness, inverted: model.inverted) else { return }
        model.close(session)
        close()
    }

    private func cancel() {
        model.close(session)
        close()
    }
}

private extension ColorRangeModel.Pick {
    var label: String {
        switch self { case .replace: "Sample color"; case .add: "Add color"; case .remove: "Remove color" }
    }
    var help: String {
        switch self {
        case .replace: "Click or drag on the image to choose its colors. Shift adds and Option removes."
        case .add: "Click or drag on the image to add its colors"
        case .remove: "Click or drag on the image to leave its colors out"
        }
    }
    var badge: String? {
        switch self { case .replace: nil; case .add: "plus"; case .remove: "minus" }
    }
}

private extension ColorRangeSamples {
    var summary: String {
        guard !samples.isEmpty else { return "No colors yet" }
        let colors = added.count == 1 ? "1 color" : "\(added.count) colors"
        return removed.isEmpty ? colors : "\(colors), \(removed.count) removed"
    }
}
