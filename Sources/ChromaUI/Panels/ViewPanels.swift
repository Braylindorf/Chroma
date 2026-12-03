// Navigator, Histogram and Info panels (pixel-derived; refresh on pixelRevision). The Info panel's Color
// Sampler rows are in `ColorSamplerReadings.swift`.
import ChromaCore
import ChromaRender
import SwiftUI

// MARK: - Navigator

public struct NavigatorPanel: View {
    @Environment(EditorSession.self) private var session
    @State private var dragOffset: CGPoint?
    public init() {}

    public var body: some View {
        let sampler = CompositeSampler.for(session)
        let doc = session.snapshot
        let rev = CompositeRevision(session)
        let vp = session.viewport
        VStack(spacing: Theme.space2) {
            GeometryReader { geo in
                let fit = fitRect(doc.size, in: geo.size)
                let scale = fit.width / CGFloat(max(doc.size.width, 1))
                let view = session.viewSize
                let visible = CGRect(x: vp.center.x - view.width / 2 / vp.zoom, y: vp.center.y - view.height / 2 / vp.zoom,
                                     width: view.width / vp.zoom, height: view.height / vp.zoom)
                let box = CGRect(x: fit.minX + visible.minX * scale, y: fit.minY + visible.minY * scale,
                                 width: visible.width * scale, height: visible.height * scale)
                ZStack(alignment: .topLeading) {
                    Group {
                        if let img = sampler.image {
                            ZStack { Checkerboard(cell: 5); Image(decorative: img, scale: 1).resizable().interpolation(.medium) }
                        } else {
                            Rectangle().fill(Theme.stage)
                        }
                    }
                    .frame(width: fit.width, height: fit.height)
                    .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
                    .offset(x: fit.minX, y: fit.minY)
                    Rectangle()
                        .strokeBorder(Theme.accent, lineWidth: 2)
                        .frame(width: max(box.width, 4), height: max(box.height, 4))
                        .offset(x: box.minX, y: box.minY)
                        .allowsHitTesting(false)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let toDoc = { (p: CGPoint) in CGPoint(x: (p.x - fit.minX) / scale, y: (p.y - fit.minY) / scale) }
                        if dragOffset == nil {
                            // Grab the box where it was pressed; a press outside jumps the box there first.
                            dragOffset = box.contains(g.startLocation)
                                ? CGPoint(x: vp.center.x - toDoc(g.startLocation).x, y: vp.center.y - toDoc(g.startLocation).y) : .zero
                        }
                        let d = toDoc(g.location), o = dragOffset ?? .zero
                        session.viewport.center = CGPoint(x: clamp(d.x + o.x, 0, CGFloat(doc.size.width)),
                                                          y: clamp(d.y + o.y, 0, CGFloat(doc.size.height)))
                    }
                    .onEnded { _ in dragOffset = nil })
                .accessibilityElement()
                .accessibilityLabel("Navigator preview")
                .accessibilityHint("Drag the box to move around the image.")
                .accessibilityAdjustableAction { dir in
                    session.viewport.center.y += (dir == .increment ? -1 : 1) * visible.height / 4
                }
            }
            .frame(minHeight: 140)
            ZoomControls()
        }
        .padding(Theme.space2)
        .background(Theme.surface)
        .task(id: rev) { sampler.refresh(session) }
    }

    private func fitRect(_ size: IntSize, in box: CGSize) -> CGRect {
        let s = min(box.width / CGFloat(max(size.width, 1)), box.height / CGFloat(max(size.height, 1)))
        let w = CGFloat(size.width) * s, h = CGFloat(size.height) * s
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }
}

/// Zoom out/in buttons, a log-scale slider and the percentage field.
struct ZoomControls: View {
    @Environment(EditorSession.self) private var session
    private let lo = log(Viewport.minZoom), hi = log(Viewport.maxZoom)

    var body: some View {
        let scale = session.canvasBackingScale
        let z = session.viewSummary.zoom / scale
        HStack(spacing: Theme.space1) {
            NumericField(value: Binding(get: { session.viewSummary.zoom * 100 },
                                        set: { session.setDisplayZoom($0 / 100, animated: false) }),
                         range: Viewport.minZoom * scale * 100...Viewport.maxZoom * scale * 100, precision: 2, unit: "%", width: 76,
                         accessibilityName: "Zoom")
            Button { session.stepZoom(up: false, animated: false) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(ChromaIconButtonStyle(size: 24)).help("Zoom out").accessibilityLabel("Zoom out")
                .disabled(because: z <= Viewport.minZoom + 1e-6 ? "Already at the smallest zoom." : nil)
            ChromaSlider(value: Binding(get: { (log(z) - lo) / (hi - lo) }, set: { setZoom(exp(lo + $0 * (hi - lo))) }),
                         range: 0...1, step: 0.02, accessibilityName: "Zoom")
            Button { session.stepZoom(up: true, animated: false) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(ChromaIconButtonStyle(size: 24)).help("Zoom in").accessibilityLabel("Zoom in")
                .disabled(because: z >= Viewport.maxZoom - 1e-6 ? "Already at the largest zoom." : nil)
        }
    }

    private func setZoom(_ v: Double) { session.viewport.zoom = clamp(v, Viewport.minZoom, Viewport.maxZoom) }
}

// MARK: - Histogram

public struct HistogramPanel: View {
    @Environment(EditorSession.self) private var session
    @State private var channel: HistogramChannel = .rgb
    public init() {}

    public var body: some View {
        let sampler = CompositeSampler.for(session)
        let rev = CompositeRevision(session)
        VStack(alignment: .leading, spacing: Theme.space2) {
            ChromaSegmented("Channel", selection: $channel, options: [
                (.rgb, "RGB"), (.luminosity, "Luma"), (.red, "Red"), (.green, "Green"), (.blue, "Blue"),
            ])
            HistogramView(histogram: sampler.histogram, channel: channel)
                .frame(height: 110)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
                .overlay { if sampler.histogram == nil { ProgressView().controlSize(.small) } }
            if let h = sampler.histogram {
                let stats = HistogramStats(channel.bins(h))
                Grid(alignment: .leading, horizontalSpacing: Theme.space3, verticalSpacing: Theme.space1) {
                    GridRow {
                        FactRow(label: "Mean", value: String(format: "%.2f", stats.mean))
                        FactRow(label: "Median", value: "\(stats.median)")
                    }
                    GridRow {
                        FactRow(label: "Std dev", value: String(format: "%.2f", stats.stdDev))
                        FactRow(label: "Pixels sampled", value: stats.pixels.formatted())
                    }
                }
            }
        }
        .padding(Theme.space2)
        .background(Theme.surface)
        .task(id: rev) { sampler.refresh(session) }
    }
}

// MARK: - Info

public struct InfoPanel: View {
    @Environment(EditorSession.self) private var session
    public init() {}

    public var body: some View {
        let doc = session.snapshot
        let p = session.pointerLocation
        let sampler = CompositeSampler.for(session)
        let revision = CompositeRevision(session)
        VStack(alignment: .leading, spacing: Theme.space3) {
            PanelSection(title: "Pointer") {
                if let p {
                    FactRow(label: "X", value: "\(Int(p.x.rounded(.down))) px")
                    FactRow(label: "Y", value: "\(Int(p.y.rounded(.down))) px")
                    if doc.bounds.contains(p.intPoint), let native = doc.activeLayer?.raster?.exact16Pixel(at: p.intPoint) {
                        let reading = SamplerReading.exact16(SIMD4<Double>(native), mode: doc.colorMode,
                                                              lab: SamplerReading.labTransform(doc))
                        ForEach(reading.channels + reading.lab, id: \.label) { FactRow(label: $0.label, value: $0.value) }
                    } else if let c = sampler.color(at: p.intPoint, revision: revision) {
                        HStack(spacing: Theme.space2) {
                            ColorChip(c, colors: session.layerRows.document.profile.interface.stored).frame(width: 16, height: 16)
                            let b = c.bytes
                            Text("R \(b.r)  G \(b.g)  B \(b.b)").font(Theme.textData).foregroundStyle(Theme.fg)
                            Spacer()
                            Text("#\(c.hex)").font(Theme.textData).foregroundStyle(Theme.muted).textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                        .help("Color from the display preview")
                        if c.a < 1 { FactRow(label: "Opacity", value: "\(Int((c.a * 100).rounded()))%") }
                    }
                    if doc.activeLayer?.raster?.surface.format != .rgba16u {
                        ForEach(SamplerReading.pointerLab(doc, at: p.intPoint,
                                                         fallback: sampler.color(at: p.intPoint, revision: revision)), id: \.label) {
                            FactRow(label: $0.label, value: $0.value)
                        }
                    }
                } else {
                    EmptyNote(text: "Move the pointer over the image.")
                }
            }
            ColorSamplerSection()
            PanelSection(title: "Selection") {
                if let b = doc.selection?.bounds {
                    FactRow(label: "Size", value: "\(b.width) × \(b.height) px")
                    FactRow(label: "Origin", value: "\(b.x), \(b.y)")
                } else {
                    EmptyNote(text: "No selection")
                }
            }
            PanelSection(title: "Document") {
                FactRow(label: "Size", value: "\(doc.size.width) × \(doc.size.height) px")
                FactRow(label: "Print size", value: String(format: "%.2f × %.2f in", Double(doc.size.width) / doc.resolution, Double(doc.size.height) / doc.resolution))
                FactRow(label: "Resolution", value: "\(NumberText.format(doc.resolution, precision: 2)) ppi")
                FactRow(label: "Profile", value: doc.colorProfile.displayName)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.space3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
        .task(id: revision) {
            if doc.activeLayer?.raster?.surface.format != .rgba16u { sampler.refresh(session) }
        }
    }
}
