// The row under Levels and Curves: the point pickers, Auto and Reset.
import ChromaCore
import ChromaRender
import SwiftUI

extension Histogram {
    var toneCounts: ToneCounts { ToneCounts(red: red, green: green, blue: blue) }
}

extension TonePoint {
    fileprivate var label: String {
        switch self { case .black: "Black point picker"; case .gray: "Gray point picker"; case .white: "White point picker" }
    }
    fileprivate var help: String {
        switch self {
        case .black: "Click the image where it should be black"
        case .gray: "Click the image where it should be neutral gray"
        case .white: "Click the image where it should be white"
        }
    }
    fileprivate var swatch: Color {
        switch self { case .black: .black; case .gray: Color(white: 0.5); case .white: .white }
    }
}

/// One settings type that Auto and the point pickers can set.
protocol ToneAdjustable: Equatable {
    func automatic(_ channel: ToneChannel, for image: ToneCounts) -> Self?
    func setting(_ point: TonePoint, to color: SIMD3<Float>, oneChannel: Bool) throws(TonePointError) -> Self
}
extension LevelsParams: ToneAdjustable {}
extension CurvesParams: ToneAdjustable {}

struct TonePointRow<Params: ToneAdjustable>: View {
    @Binding var params: Params
    var channel: ToneChannel
    /// Nil where there is no image to read, which leaves Reset.
    var source: AdjustmentSource?
    /// Why Reset has nothing to do.
    var resetReason: String?
    var reset: () -> Void
    /// Runs after Auto, a pick or a reset has changed the settings.
    var onCommit: () -> Void
    @Environment(EditorSession.self) private var session: EditorSession?

    var body: some View {
        let automatic = source?.histogram.flatMap { params.automatic(channel, for: $0.toneCounts) }
        HStack(spacing: Theme.space1) {
            if let source, let session {
                ForEach(TonePoint.allCases.filter { $0 != .gray || !source.isOneChannel(in: session) }, id: \.self) { point in
                    picker(point, source, session)
                }
            }
            Spacer(minLength: Theme.space1)
            if source != nil {
                Button("Auto") { change(automatic) }
                    .buttonStyle(ChromaButtonStyle(.ghost))
                    .help("Stretch the tones to black and white, clipping 0.1% of the pixels at each end")
                    .disabled(because: automatic == nil ? autoReason : nil)
            }
            Button("Reset") { reset(); onCommit() }
                .buttonStyle(ChromaButtonStyle(.ghost))
                .help("Return this channel to its default settings")
                .disabled(because: resetReason)
        }
        .onChange(of: source?.pickCount) {
            if let source, let session { apply(source.takePicks(), session) }
        }
        .onDisappear { source?.stop() }
    }

    private var autoReason: String {
        guard let histogram = source?.histogram else { return source?.problem ?? "The image’s tones are still being read." }
        return histogram.pixelCount == 0 ? "There are no pixels to measure." : "These pixels all have the same tone."
    }

    private func picker(_ point: TonePoint, _ source: AdjustmentSource, _ session: EditorSession) -> some View {
        let isOn = source.picking == point
        return Button { source.togglePicker(point, in: session) } label: {
            Image(systemName: "eyedropper")
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(point.swatch).overlay(Circle().stroke(Theme.muted, lineWidth: 1))
                        .frame(width: 6, height: 6).offset(x: 3, y: 1)
                }
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: isOn))
        .help(point.help)
        .accessibilityLabel(point.label)
        .accessibilityValue(isOn ? "On" : "Off")
    }

    private func apply(_ picks: [AdjustmentSource.Pick], _ session: EditorSession) {
        for pick in picks {
            do {
                change(try params.setting(pick.point, to: pick.color, oneChannel: source?.isOneChannel(in: session) == true))
            } catch {
                session.showMessage("\(error)")
            }
        }
    }

    private func change(_ new: Params?) {
        guard let new, new != params else { return }
        params = new
        onCommit()
    }
}
