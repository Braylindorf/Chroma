// The bottom status bar: editable zoom, document size and profile, pointer position, and the app's single place
// for status messages (they clear after a few seconds).
//
// Observation: each part reads only what it shows. The zoom field reads `viewSummary` (not the viewport,
// so panning doesn't re-render it), document facts come from `layerRows.document`, and the pointer
// readout is an AppKit view fed by `session.pointerFeed` that redraws at most 60 times a second.
import AppKit
import ChromaCore
import SwiftUI

struct StatusBar: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        HStack(spacing: Theme.space3) {
            ZoomField()
            CanvasExposureField()
            Divider().frame(height: 12)
            DocumentInfo()
            Divider().frame(height: 12)
            PointerReadout()
            Divider().frame(height: 12)
            StatusMessage()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.space3)
        .frame(height: OptionMetrics.statusHeight)
        .background(Theme.surface)
    }
}

private struct ZoomField: View {
    @Environment(EditorSession.self) private var session
    @State private var text = ""
    @FocusState private var focused: Bool

    private static func format(_ zoom: Double) -> String { StatusBarFormat.zoom(zoom) }

    var body: some View {
        let zoom = session.viewSummary.zoom
        TextField("Zoom", text: $text)
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(Theme.textData)
            .multilineTextAlignment(.trailing)
            .focused($focused)
            .frame(width: 56, height: 18)
            .padding(.horizontal, Theme.space1)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(focused ? Theme.stage : .clear))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(focused ? Theme.accent : Theme.line, lineWidth: focused ? 2 : 1))
            .help("Zoom in display pixels — type a percentage and press Return")
            .accessibilityLabel("Zoom")
            .onAppear { text = Self.format(zoom) }
            .onChange(of: zoom) { _, z in if !focused { text = Self.format(z) } }
            .onChange(of: focused) { _, f in if !f { text = Self.format(session.viewSummary.zoom) } }
            .onSubmit {
                let v = Double(text.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
                if let v, v.isFinite, v > 0 { session.setDisplayZoom(v / 100) }
                text = Self.format(session.viewSummary.zoom)
                CanvasFocus.restore()
            }
    }
}

private struct CanvasExposureField: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        if session.exposureUnavailableReason == nil {
            NumericField(value: Binding(get: { session.viewExposure }, set: { session.setViewExposure($0) }),
                         range: EditorSession.viewExposureRange, precision: 1, unit: "EV", step: 0.5, width: 72,
                         accessibilityName: "Exposure")
                .help("Canvas exposure in stops, from −10 to +10. Changes the view only.")
        }
    }
}

/// Zoom as the status bar and window subtitle show it.
enum StatusBarFormat {
    static func zoom(_ zoom: Double) -> String {
        let pct = zoom * 100
        return pct >= 10 ? "\(Int(pct.rounded()))%" : String(format: "%.1f%%", pct)
    }
}

private struct DocumentInfo: View {
    @Environment(EditorSession.self) private var session
    var body: some View {
        let d = session.layerRows.document
        HStack(spacing: 0) {
            Text("\(d.size.width) × \(d.size.height) px · \(NumberText.format(d.resolution, precision: 0)) ppi")
            if !d.profile.label.isEmpty {
                Text(" · ")
                ProfileFactMenu(facts: d.profile)
            }
        }
        .font(Theme.textLabel)
        .foregroundStyle(Theme.muted)
        .lineLimit(1)
        .fixedSize()
    }
}

/// The document's profile name; a click offers Assign Profile, Convert to Profile and Color Settings.
private struct ProfileFactMenu: View {
    let facts: DocumentProfileFacts
    @Environment(EditorSession.self) private var session

    var body: some View {
        Menu {
            Button("Assign Profile…") { session.activeDialog = .colorProfile(convert: false) }
                .disabledMenuItem(because: session.profileCommandReason(.assign))
                .keepsHelpInMenuWithHelp()
            Button("Convert to Profile…") { session.activeDialog = .colorProfile(convert: true) }
                .disabledMenuItem(because: session.profileCommandReason(.convert))
                .keepsHelpInMenuWithHelp()
            Divider()
            Button("Color Settings…") { ColorSettingsWindow.show() }
        } label: {
            Text(facts.label).font(Theme.textLabel)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help((facts.note.map { $0 + " " } ?? "") + "Click to assign or convert the profile.")
        .accessibilityLabel("Color profile, \(facts.label)")
        .accessibilityHint("Opens Assign Profile, Convert to Profile and Color Settings.")
    }
}

/// "X 123  Y 456" under the pointer. AppKit-drawn from `pointerFeed`, so pointer moves cost no SwiftUI work.
private struct PointerReadout: NSViewRepresentable {
    @Environment(EditorSession.self) private var session

    func makeNSView(context: Context) -> PointerReadoutView { PointerReadoutView(feed: session.pointerFeed) }
    func updateNSView(_ v: PointerReadoutView, context: Context) { v.attach(session.pointerFeed) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PointerReadoutView, context: Context) -> CGSize? {
        PointerReadoutView.size
    }
}

final class PointerReadoutView: NSView {
    /// Fixed width so the message beside it doesn't shift as the numbers change.
    static let size = CGSize(width: 120, height: 18)
    private weak var feed: PointerFeed?
    private var shown: (x: Int, y: Int, inside: Bool)??
    private static let font = Theme.NS.textData

    init(feed: PointerFeed) {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Pointer position")
        attach(feed)
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { Self.size }
    override var isFlipped: Bool { true }

    func attach(_ f: PointerFeed) {
        guard f !== feed else { return }
        feed = f
        f.onChange = { [weak self] in self?.throttle.submit(f.location ?? CGPoint(x: -1e9, y: -1e9)) }
        feedChanged()
    }

    /// At most 60 redraws a second (pen tablets and 120 Hz trackpads report faster), always landing the
    /// last position.
    private lazy var throttle = PointerPublisher(interval: 1.0 / 60) { [weak self] _ in self?.feedChanged() }

    private func feedChanged() {
        guard let f = feed else { return }
        let value = f.location.map { p -> (x: Int, y: Int, inside: Bool) in
            let inside = p.x >= 0 && p.y >= 0 && p.x < Double(f.documentSize.width) && p.y < Double(f.documentSize.height)
            return (Int(p.x.rounded(.down)), Int(p.y.rounded(.down)), inside)
        }
        if let old = shown, old?.x == value?.x, old?.y == value?.y, old?.inside == value?.inside { return }
        shown = .some(value)
        // Draws at the next display refresh.
        needsDisplay = true
        setAccessibilityValue(value.map { "X \($0.x), Y \($0.y)" } ?? "Outside the canvas")
    }

    override func draw(_ dirtyRect: NSRect) {
        let value = shown ?? nil
        let color = (value?.inside ?? false) ? Theme.NS.fg : Theme.NS.muted
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let x = value.map { String($0.x) } ?? "–", y = value.map { String($0.y) } ?? "–"
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        let top = ((bounds.height - lineHeight) / 2).rounded()
        NSAttributedString(string: "X \(x)", attributes: attrs).draw(at: NSPoint(x: 0, y: top))
        NSAttributedString(string: "Y \(y)", attributes: attrs).draw(at: NSPoint(x: bounds.width / 2, y: top))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private struct StatusMessage: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = session.isWindowVisible
        let message = visible ? session.statusMessage : nil
        let deadline = session.statusMessageDeadline
        let hasExpired = deadline.map { $0 <= .now } ?? false
        let analyzing = visible && session.foregroundAnalysisInProgress
        let opening = visible && session.app.activeSession === session ? session.app.openingMessage : nil
        let filling = visible ? session.contentAwareProgress : nil
        let converting = visible && session.isConvertingMode
        // Only the profile and ink conversion worker can be cancelled; a plain mode change just finishes.
        let cancellable = converting && session.inkConversion != nil
        HStack(spacing: Theme.space1) {
            if (visible && session.isSaving) || analyzing || filling != nil || converting || opening != nil {
                ProgressView().controlSize(.mini)
            }
            Text(filling.map { "\($0)… Press Esc to cancel." }
                 ?? (converting ? (cancellable ? "Converting colors… Press Esc to cancel." : "Converting colors…") : nil)
                 ?? (analyzing ? "Finding foreground objects…" : nil)
                 ?? (session.isSaving ? message : opening)
                 ?? (hasExpired ? "" : message ?? ""))
                .font(Theme.textLabel)
                .foregroundStyle(Theme.fg)
                .lineLimit(1)
                .truncationMode(.tail)
            if cancellable {
                Button("Cancel") { session.cancelRunningConversion() }
                    .buttonStyle(.link)
                    .font(Theme.textLabel)
                    .help("Stop the conversion. The document stays as it was.")
                    .accessibilityLabel("Cancel conversion")
            }
        }
        .animation(reduceMotion || !visible ? nil : Theme.ease(Theme.dur2), value: message)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .task(id: message.map { "\(session.statusMessageRevision)|\($0)" }) {
            guard let message, let deadline else { return }
            try? await ContinuousClock().sleep(until: deadline)
            if !Task.isCancelled, session.isWindowVisible, session.statusMessageDeadline == deadline,
               session.statusMessage == message, !session.isSaving {
                session.statusMessage = nil
            }
        }
    }
}
