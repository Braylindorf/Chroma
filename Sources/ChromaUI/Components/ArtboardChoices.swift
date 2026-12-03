// The choices the options bar and Properties offer for an artboard. Both act on the same board, so they share what each
// choice means; each lays out its own controls.
import ChromaCore
import ChromaTools
import SwiftUI

enum ArtboardHelp {
    static let size = "Choose an artboard size in pixels"
    static let orientation = "Artboard orientation"
    static let background = "Fill below the artboard’s layers"
}

enum ArtboardOrientation: String, CaseIterable {
    case portrait = "Portrait"
    case landscape = "Landscape"

    init(_ size: IntSize) { self = size.width > size.height ? .landscape : .portrait }
}

/// The background menu's items.
enum ArtboardFill: String, CaseIterable {
    case white = "White"
    case black = "Black"
    case transparent = "Transparent"
    case custom = "Other"

    init(_ background: Artboard.Background) {
        switch background {
        case .white: self = .white
        case .black: self = .black
        case .transparent: self = .transparent
        case .color: self = .custom
        }
    }

    func value(color: RGBA) -> Artboard.Background {
        switch self {
        case .white: .white
        case .black: .black
        case .transparent: .transparent
        case .custom: .color(color)
        }
    }
}

/// A board, or with no ID the settings for the next new one.
extension EditorSession {
    /// The size menu's item. Custom stays chosen for a board whose size is also a preset's.
    func artboardPreset(of size: IntSize, on id: LayerID?) -> Binding<ArtboardPreset> {
        Binding(get: { self.customSizedArtboards.contains(id) ? .custom : ArtboardPreset(matching: size) }, set: { preset in
            if let size = preset.size {
                self.customSizedArtboards.remove(id)
                self.setArtboardSize(size, on: id)
            } else {
                self.customSizedArtboards.insert(id)
            }
        })
    }

    func artboardOrientation(of size: IntSize, on id: LayerID?) -> Binding<ArtboardOrientation> {
        Binding(get: { ArtboardOrientation(size) }, set: { choice in
            guard choice != ArtboardOrientation(size) else { return }
            self.setArtboardSize(IntSize(width: size.height, height: size.width), on: id)
        })
    }

    func setArtboardSize(_ size: IntSize, on id: LayerID?) {
        if let id { resizeArtboard(id, to: size) } else { options.artboard.size = size }
    }
}

/// The background's color well and menu, for the host to lay out. The swatch shows the board's background. Editing it
/// there, or choosing Other, makes it a custom color.
struct ArtboardBackgroundEditor<Content: View>: View {
    var board: LayerID?
    var background: Artboard.Background
    var chipSize = CGSize(width: 40, height: 22)
    @ViewBuilder var content: (_ well: ArtboardBackgroundWell, _ fill: Binding<ArtboardFill>) -> Content
    @Environment(EditorSession.self) private var session
    /// The picker's color while it is open; it becomes the board's background when the picker commits.
    @State private var customColor: RGBA?
    @State private var pickerOpen = false

    var body: some View {
        let shown = customColor ?? (background == .transparent && pickerOpen ? .white : background.color)
        content(ArtboardBackgroundWell(color: Binding(get: { shown }, set: { customColor = $0 }), isPresented: $pickerOpen,
                                       isBoard: board != nil, chipSize: chipSize, onCommit: {
            if let customColor {
                set(.color(customColor))
                self.customColor = nil
            }
        }), Binding(get: { customColor != nil || pickerOpen ? .custom : ArtboardFill(background) }, set: { choice in
            if choice == .custom {
                pickerOpen = true
            } else {
                customColor = nil
                set(choice.value(color: background.color))
            }
        }))
    }

    private func set(_ background: Artboard.Background) {
        if let board { session.setArtboardBackground(board, to: background) } else { session.options.artboard.background = background }
    }
}

struct ArtboardBackgroundWell: View {
    @Binding var color: RGBA
    @Binding var isPresented: Bool
    /// A board's color is the document's; the next new board's is the app's.
    var isBoard: Bool
    var chipSize: CGSize
    var onCommit: () -> Void
    @Environment(EditorSession.self) private var session

    var body: some View {
        let colors = session.layerRows.document.profile.interface
        ColorWell(label: "Artboard Background Color", color: $color, showsAlpha: true, editsStoredColor: isBoard,
                  chipSize: chipSize, isPresented: $isPresented, onCommit: onCommit)
            .environment(\.documentColors, isBoard ? colors.stored : colors)
    }
}
