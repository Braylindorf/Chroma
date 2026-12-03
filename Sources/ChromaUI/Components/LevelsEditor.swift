// Levels editor: histogram, input black/gamma/white, output black/white, Auto and the point pickers.
import ChromaCore
import ChromaRender
import SwiftUI

enum LevelsChannelKind: String, CaseIterable, Identifiable {
    case rgb, red, green, blue
    var id: String { rawValue }
    var label: String { switch self { case .rgb: "RGB"; case .red: "Red"; case .green: "Green"; case .blue: "Blue" } }
    var keyPath: WritableKeyPath<LevelsParams, LevelsChannel> {
        switch self { case .rgb: \.rgb; case .red: \.red; case .green: \.green; case .blue: \.blue }
    }
    var tone: ToneChannel {
        switch self { case .rgb: .all; case .red: .red; case .green: .green; case .blue: .blue }
    }
    var histogramChannel: HistogramChannel {
        switch self { case .rgb: .luminosity; case .red: .red; case .green: .green; case .blue: .blue }
    }
}

struct LevelsEditor: View {
    @Binding var params: LevelsParams
    var source: AdjustmentSource?
    var onCommit: () -> Void
    @State private var channel: LevelsChannelKind = .rgb

    private var ch: Binding<LevelsChannel> {
        Binding(get: { params[keyPath: channel.keyPath] }, set: { params[keyPath: channel.keyPath] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            ChromaSegmented("Channel", selection: $channel, options: LevelsChannelKind.allCases.map { ($0, $0.label) })
            HistogramView(histogram: source?.histogram, channel: channel.histogramChannel, neutral: false)
                .frame(height: 96)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
            inputHandles
            HStack(spacing: Theme.space2) {
                NumericField(value: byte(\.inputBlack), range: 0...253, accessibilityName: "Input black", onCommit: onCommit)
                Spacer()
                NumericField(value: gammaBinding, range: 0.01...9.99, precision: 2, step: 0.01, width: 56,
                             accessibilityName: "Midtones", onCommit: onCommit)
                Spacer()
                NumericField(value: byte(\.inputWhite), range: 2...255, accessibilityName: "Input white", onCommit: onCommit)
            }
            Text("Output levels").font(Theme.textLabel).foregroundStyle(Theme.muted).padding(.top, Theme.space1)
            outputHandles
            HStack {
                NumericField(value: byte(\.outputBlack), range: 0...255, accessibilityName: "Output black", onCommit: onCommit)
                Spacer()
                NumericField(value: byte(\.outputWhite), range: 0...255, accessibilityName: "Output white", onCommit: onCommit)
            }
            TonePointRow(params: $params, channel: channel.tone, source: source,
                         resetReason: ch.wrappedValue.isIdentity ? "These levels are unchanged." : nil,
                         reset: { ch.wrappedValue = LevelsChannel() }, onCommit: onCommit)
        }
    }

    private func byte(_ kp: WritableKeyPath<LevelsChannel, Float>) -> Binding<Double> {
        Binding(get: { Double(ch.wrappedValue[keyPath: kp] * 255).rounded() },
                set: { v in
                    var c = ch.wrappedValue
                    c[keyPath: kp] = Float(v / 255)
                    // Keep black below white.
                    if c.inputBlack > c.inputWhite - 2 / 255 {
                        if kp == \LevelsChannel.inputBlack { c.inputBlack = c.inputWhite - 2 / 255 } else { c.inputWhite = c.inputBlack + 2 / 255 }
                    }
                    ch.wrappedValue = c
                })
    }

    private var gammaBinding: Binding<Double> {
        Binding(get: { Double(ch.wrappedValue.gamma) }, set: { ch.wrappedValue.gamma = Float(clamp($0, 0.01, 9.99)) })
    }

    // MARK: Handles

    private var inputHandles: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let c = ch.wrappedValue
            let black = CGFloat(c.inputBlack), white = CGFloat(c.inputWhite)
            let mid = black + (white - black) * CGFloat(pow(0.5, Double(c.gamma)))
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Theme.line).frame(height: 1).offset(y: 0)
                handle(fill: .black, x: black * w, name: "Input black") { x in
                    byte(\.inputBlack).wrappedValue = Double(clamp(x / w, 0, 1) * 255).rounded()
                }
                handle(fill: Color(white: 0.5), x: mid * w, name: "Midtones") { x in
                    let u = clamp((x / w - black) / max(white - black, 0.001), 0.001, 0.999)
                    gammaBinding.wrappedValue = clamp(log(Double(u)) / log(0.5), 0.01, 9.99)
                }
                handle(fill: .white, x: white * w, name: "Input white") { x in
                    byte(\.inputWhite).wrappedValue = Double(clamp(x / w, 0, 1) * 255).rounded()
                }
            }
            .coordinateSpace(.named("levelsTrack"))
        }
        .frame(height: 14)
        .padding(.horizontal, 6)
    }

    private var outputHandles: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let c = ch.wrappedValue
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 8)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.line, lineWidth: 1))
                handle(fill: .black, x: CGFloat(c.outputBlack) * w, name: "Output black") { x in
                    byte(\.outputBlack).wrappedValue = Double(clamp(x / w, 0, 1) * 255).rounded()
                }
                .offset(y: 8)
                handle(fill: .white, x: CGFloat(c.outputWhite) * w, name: "Output white") { x in
                    byte(\.outputWhite).wrappedValue = Double(clamp(x / w, 0, 1) * 255).rounded()
                }
                .offset(y: 8)
            }
            .coordinateSpace(.named("levelsTrack"))
        }
        .frame(height: 22)
        .padding(.horizontal, 6)
    }

    /// A triangle handle that drags horizontally (pointer only; fields give keyboard access).
    private func handle(fill: Color, x: CGFloat, name: String, onDrag: @escaping (CGFloat) -> Void) -> some View {
        Triangle()
            .fill(fill)
            .overlay(Triangle().stroke(Theme.muted, lineWidth: 1))
            .frame(width: 12, height: 12)
            .contentShape(Rectangle().inset(by: -6))
            .offset(x: x - 6)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("levelsTrack"))
                .onChanged { g in onDrag(g.location.x) }
                .onEnded { _ in onCommit() })
            .accessibilityHidden(true)
            .help("Drag to set \(name.lowercased())")
    }
}

nonisolated private struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
