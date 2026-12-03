// Histogram drawing shared by the Histogram panel, Levels and Curves.
import ChromaCore
import ChromaRender
import SwiftUI

enum HistogramChannel: String, CaseIterable, Identifiable {
    case rgb, luminosity, red, green, blue
    var id: String { rawValue }
    var label: String {
        switch self { case .rgb: "RGB"; case .luminosity: "Luminosity"; case .red: "Red"; case .green: "Green"; case .blue: "Blue" }
    }
    func bins(_ h: Histogram) -> [UInt32] {
        switch self {
        case .rgb, .luminosity: h.luminosity
        case .red: h.red
        case .green: h.green
        case .blue: h.blue
        }
    }
}

/// Filled histogram. `.rgb` overlays the three channels (additive look); others draw one channel.
struct HistogramView: View {
    var histogram: Histogram?
    var channel: HistogramChannel
    /// Fill for single channels in neutral contexts (Levels/Curves backdrops use muted).
    var neutral = false

    var body: some View {
        Canvas { ctx, size in
            guard let h = histogram, h.pixelCount > 0 else { return }
            func path(_ bins: [UInt32], peak: Double) -> Path {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: size.height))
                for (i, v) in bins.enumerated() {
                    let x = CGFloat(i) / 255 * size.width
                    // Square-root scale keeps detail visible next to tall spikes.
                    let y = size.height - CGFloat((Double(v) / peak).squareRoot()) * size.height
                    p.addLine(to: CGPoint(x: x, y: y))
                }
                p.addLine(to: CGPoint(x: size.width, y: size.height))
                p.closeSubpath()
                return p
            }
            func peak(_ bins: [[UInt32]]) -> Double { Double(max(bins.flatMap { $0 }.max() ?? 1, 1)) }
            switch channel {
            case .rgb where !neutral:
                let pk = peak([h.red, h.green, h.blue])
                ctx.blendMode = .plusLighter
                ctx.fill(path(h.red, peak: pk), with: .color(ChannelPalette.red.opacity(0.7)))
                ctx.fill(path(h.green, peak: pk), with: .color(ChannelPalette.green.opacity(0.7)))
                ctx.fill(path(h.blue, peak: pk), with: .color(ChannelPalette.blue.opacity(0.7)))
            default:
                let bins = channel.bins(h)
                let channelColor: Color = switch channel {
                case .red: ChannelPalette.red
                case .green: ChannelPalette.green
                case .blue: ChannelPalette.blue
                default: Theme.muted
                }
                let color = neutral ? Theme.muted.opacity(0.35) : channelColor
                ctx.fill(path(bins, peak: peak([bins])), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Mean, standard deviation, median and count for one channel.
struct HistogramStats {
    var mean: Double
    var stdDev: Double
    var median: Int
    var pixels: Int

    init(_ bins: [UInt32]) {
        let total = bins.reduce(0.0) { $0 + Double($1) }
        pixels = Int(total)
        guard total > 0 else { mean = 0; stdDev = 0; median = 0; return }
        let m = bins.enumerated().reduce(0.0) { $0 + Double($1.offset) * Double($1.element) } / total
        mean = m
        stdDev = (bins.enumerated().reduce(0.0) { $0 + pow(Double($1.offset) - m, 2) * Double($1.element) } / total).squareRoot()
        var run = 0.0
        median = 0
        for (i, v) in bins.enumerated() {
            run += Double(v)
            if run >= total / 2 { median = i; break }
        }
    }
}
