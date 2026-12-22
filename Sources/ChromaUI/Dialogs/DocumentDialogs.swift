// Image ▸ Image Size, Canvas Size and Rotate Canvas.
import ChromaCore
import ChromaTools
import SwiftUI

let maxDocumentSide = Double(ImageOps.maximumSide)

/// A width or height field shown in `unit`, stored in pixels.
private struct SizeField: View {
    var label: String
    @Binding var pixels: Double
    var unit: LengthUnit
    var resolution: Double
    var reference: Double
    var body: some View {
        let maxV = unit.fromPixels(maxDocumentSide, resolution: resolution, reference: reference)
        let minV = unit.fromPixels(1, resolution: resolution, reference: reference)
        LabeledNumberField(label: label, value: Binding(
            get: { NumberText.quantize(unit.fromPixels(pixels, resolution: resolution, reference: reference), precision: unit.precision) },
            set: { pixels = max(1, unit.toPixels($0, resolution: resolution, reference: reference).rounded()) }),
            range: NumberText.quantize(minV, precision: unit.precision)...maxV, precision: unit.precision, unit: unit.suffix, width: 110)
    }
}

private func unitPicker(_ selection: Binding<LengthUnit>, allowPercent: Bool) -> some View {
    ChromaMenuPicker(label: "Units", selection: selection) {
        ForEach(LengthUnit.allCases.filter { allowPercent || $0 != .percent }) { Text($0.label).tag($0) }
    }
}

// MARK: - New Document (see NewDocumentDialog.swift)

func memory(_ w: Int, _ h: Int, format: PixelFormat) -> String {
    // Shown for a size being refused too, which can be past what an integer holds.
    ByteCountFormatter.string(fromByteCount: Int64(clamping: UInt64(min(Double(w) * Double(h) * Double(format.bytesPerPixel), 0x1p63))), countStyle: .memory)
}

// MARK: - Image Size

struct ImageSizeDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var width = 0.0
    @State private var height = 0.0
    @State private var resolution = 72.0
    @State private var unit: LengthUnit = .pixels
    @State private var constrain = true
    @State private var resample = true
    @State private var interpolation: Interpolation = .bicubic
    @State private var scaling = ResolutionScaling()
    @State private var loaded = false

    var body: some View {
        let doc = session.snapshot
        let ow = Double(doc.size.width), oh = Double(doc.size.height)
        let size = resample ? IntSize(width: Int(width), height: Int(height)) : doc.size
        let invalid = loaded ? DocumentSizeLimit.reason(size, in: doc) : nil
        DialogFrame(title: "Image Size", okDisabledReason: invalid, width: 420, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                FactRow(label: "Current", value: "\(doc.size.width) × \(doc.size.height) px · \(NumberText.format(doc.resolution, precision: 2)) ppi")
                Grid(alignment: .leading, horizontalSpacing: Theme.space3, verticalSpacing: Theme.space2) {
                    GridRow {
                        SizeField(label: "Width", pixels: Binding(get: { width }, set: { v in
                            width = v; if constrain { height = max(1, (v * oh / ow).rounded()) }
                        }), unit: unit, resolution: resolution, reference: ow)
                        .disabled(because: resample ? nil : "Turn on Resample to change the pixel size.")
                        unitPicker($unit, allowPercent: true)
                    }
                    GridRow {
                        SizeField(label: "Height", pixels: Binding(get: { height }, set: { v in
                            height = v; if constrain { width = max(1, (v * ow / oh).rounded()) }
                        }), unit: unit, resolution: resolution, reference: oh)
                        .disabled(because: resample ? nil : "Turn on Resample to change the pixel size.")
                        Toggle("Constrain proportions", isOn: $constrain).toggleStyle(.chroma)
                    }
                    GridRow {
                        LabeledNumberField(label: "Resolution", value: Binding(get: { resolution }, set: { r in
                            // With resampling, physical units keep their print size; otherwise pixels stay.
                            if resample {
                                (width, height) = scaling.size(width, height, from: resolution, to: r, unit: unit) { max(1, $0.rounded()) }
                            }
                            resolution = r
                        }), range: 1...10000, precision: 2, unit: "ppi", width: 110)
                    }
                }
                .onChange(of: resample) { _, on in if !on { width = ow; height = oh } }
                Group {
                    if !resample {
                        Text("Without resampling, only the print size changes. Pixel dimensions stay \(Int(ow)) × \(Int(oh)).")
                            .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    }
                }
                HStack {
                    Toggle("Resample", isOn: $resample).toggleStyle(.chroma)
                    Spacer()
                    Picker("Resample method", selection: $interpolation) {
                        ForEach(Interpolation.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .disabled(because: resample ? nil : "Turn on Resample to choose a method.")
                }
                if let invalid { InlineError(text: invalid) }
                FactRow(label: "New size", value: "\(Int(width)) × \(Int(height)) px · \(memory(Int(width), Int(height), format: doc.pixelFormat))")
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            width = ow; height = oh; resolution = doc.resolution
        }
    }

    private func ok() {
        let size = resample ? IntSize(width: Int(width), height: Int(height)) : session.document.size
        session.resizeImage(to: size, interpolation: interpolation, resolution: resolution)
        close()
    }
}

// MARK: - Canvas Size

struct CanvasSizeDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var width = 0.0
    @State private var height = 0.0
    @State private var unit: LengthUnit = .pixels
    @State private var relative = false
    @State private var anchor: CanvasAnchor = .center
    @State private var fill: ExtensionFill = .background
    @State private var custom = RGBA.white
    @State private var loaded = false

    enum ExtensionFill: String, CaseIterable { case background, foreground, white, black, gray, transparent, other }

    var body: some View {
        let doc = session.snapshot
        let ow = Double(doc.size.width), oh = Double(doc.size.height)
        let newW = relative ? ow + width : width, newH = relative ? oh + height : height
        let invalid = newW < 1 || newH < 1 ? "The canvas must be at least 1 pixel each way."
            : DocumentSizeLimit.reason(IntSize(width: Int(newW), height: Int(newH)), in: doc)
        DialogFrame(title: "Canvas Size", okDisabledReason: invalid, width: 440, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                FactRow(label: "Current", value: "\(doc.size.width) × \(doc.size.height) px")
                HStack(alignment: .top, spacing: Theme.space4) {
                    VStack(alignment: .leading, spacing: Theme.space2) {
                        relativeField("Width", $width, reference: ow, resolution: doc.resolution)
                        relativeField("Height", $height, reference: oh, resolution: doc.resolution)
                        unitPicker($unit, allowPercent: true)
                        Toggle("Relative", isOn: Binding(get: { relative }, set: { r in
                            relative = r
                            width = r ? 0 : ow; height = r ? 0 : oh
                        })).toggleStyle(.chroma)
                    }
                    VStack(alignment: .leading, spacing: Theme.space1) {
                        Text("Anchor").font(Theme.textLabel).foregroundStyle(Theme.muted)
                        AnchorGrid(anchor: $anchor)
                    }
                }
                HStack {
                    ChromaMenuPicker(label: "Extension color", selection: $fill) {
                        Text("Background").tag(ExtensionFill.background)
                        Text("Foreground").tag(ExtensionFill.foreground)
                        Divider()
                        Text("White").tag(ExtensionFill.white)
                        Text("Black").tag(ExtensionFill.black)
                        Text("Gray").tag(ExtensionFill.gray)
                        Text("Transparent").tag(ExtensionFill.transparent)
                        Divider()
                        Text("Other…").tag(ExtensionFill.other)
                    }
                    if fill == .other {
                        ColorWell(label: "Extension color", color: $custom)
                            .environment(\.documentColors, session.layerRows.document.profile.interface)
                    }
                }
                if let invalid { InlineError(text: invalid) }
                FactRow(label: "New size", value: "\(Int(max(newW, 0))) × \(Int(max(newH, 0))) px")
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            width = ow; height = oh
        }
    }

    private func relativeField(_ label: String, _ px: Binding<Double>, reference: Double, resolution: Double) -> some View {
        let u = unit == .percent && relative ? LengthUnit.pixels : unit
        let lo = relative ? -reference + 1 : 1
        return LabeledNumberField(label: label, value: Binding(
            get: { NumberText.quantize(u.fromPixels(px.wrappedValue, resolution: resolution, reference: reference), precision: u.precision) },
            set: { px.wrappedValue = u.toPixels($0, resolution: resolution, reference: reference).rounded() }),
            range: u.fromPixels(lo, resolution: resolution, reference: reference)...u.fromPixels(maxDocumentSide, resolution: resolution, reference: reference),
            precision: u.precision, unit: u.suffix, width: 110)
    }

    private func ok() {
        let doc = session.document
        let w = relative ? Double(doc.size.width) + width : width
        let h = relative ? Double(doc.size.height) + height : height
        let size = IntSize(width: Int(w), height: Int(h))
        if size != doc.size {
            switch fill {
            case .background: session.resizeCanvas(to: size, anchor: anchor, swatch: .background)
            case .foreground: session.resizeCanvas(to: size, anchor: anchor, swatch: .foreground)
            case .white: session.resizeCanvas(to: size, anchor: anchor, interfaceFill: .white)
            case .black: session.resizeCanvas(to: size, anchor: anchor, interfaceFill: .black)
            case .gray: session.resizeCanvas(to: size, anchor: anchor, interfaceFill: RGBA(white: 0.5))
            case .transparent: session.resizeCanvas(to: size, anchor: anchor, interfaceFill: nil)
            case .other: session.resizeCanvas(to: size, anchor: anchor, interfaceFill: custom)
            }
        }
        close()
    }
}

// MARK: - Rotate Canvas

struct RotateCanvasDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var angle = 0.0
    @State private var clockwise = true

    var body: some View {
        DialogFrame(title: "Rotate Canvas", okDisabledReason: angle == 0 ? "Enter an angle other than 0°." : nil,
                    width: 340, onOK: ok, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                LabeledNumberField(label: "Angle", value: $angle, range: -359.99...359.99, precision: 2, unit: "°", width: 100)
                ChromaSegmented("Direction", selection: $clockwise, options: [(true, "Clockwise"), (false, "Counterclockwise")])
            }
        }
    }

    private func ok() {
        session.rotateCanvas(.arbitrary(degrees: clockwise ? angle : -angle))
        close()
    }
}
