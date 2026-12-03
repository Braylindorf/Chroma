import ChromaCore
import ChromaTools
import SwiftUI

struct ArtboardControls: View {
    @Environment(EditorSession.self) private var session
    /// The picker's color while it is open; it becomes the board's background when the picker commits.
    @State private var customColor: RGBA?
    @State private var showCustomPreset = false
    @State private var pickerOpen = false

    private enum Orientation: String, CaseIterable {
        case portrait = "Portrait"
        case landscape = "Landscape"
    }

    private enum Background: String, CaseIterable {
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

    var body: some View {
        let colors = session.layerRows.document.profile.interface
        let document = session.snapshot
        let layer = ArtboardTools.active(in: document)
        let board = layer?.artboard
        let size = board?.rect.size ?? session.options.artboard.size
        let background = board?.background ?? session.options.artboard.background
        let orientation: Orientation = size.width > size.height ? .landscape : .portrait
        let locked = layer?.locks.contains(.position) == true
        Group {
            OptionMenu(label: "Size", selection: Binding(get: {
                if showCustomPreset { return .custom }
                return ArtboardPreset.allCases.first { preset in
                    guard let standard = preset.size else { return false }
                    return standard == size || IntSize(width: standard.height, height: standard.width) == size
                } ?? .custom
            }, set: { preset in
                showCustomPreset = preset == .custom
                if let size = preset.size { setSize(size, on: layer?.id) }
            }), options: ArtboardPreset.allCases, title: \.rawValue, help: "Choose an artboard size in pixels", width: 160)
            IntScrubField(label: "W", value: Binding(get: { size.width }, set: {
                setSize(IntSize(width: $0, height: size.height), on: layer?.id)
            }), range: 1...max(1, document.size.width), unit: "px", help: "Artboard width", commitsOnDragEnd: true)
            IntScrubField(label: "H", value: Binding(get: { size.height }, set: {
                setSize(IntSize(width: size.width, height: $0), on: layer?.id)
            }), range: 1...max(1, document.size.height), unit: "px", help: "Artboard height", commitsOnDragEnd: true)
            OptionMenu(label: "", selection: Binding(get: { orientation }, set: { choice in
                guard choice != orientation else { return }
                setSize(IntSize(width: size.height, height: size.width), on: layer?.id)
            }), options: Orientation.allCases, title: \.rawValue, help: "Artboard orientation", width: 110)
        }
        .disabled(because: locked ? "The artboard position is locked." : nil)
        .onChange(of: layer?.id) { _, _ in showCustomPreset = false }
        OptionDivider()
        // The swatch shows the board's background; editing it there, or choosing Other, makes it a custom color.
        let shown = customColor ?? (background == .transparent && pickerOpen ? .white : background.color)
        ColorWell(label: "Artboard Background Color", color: Binding(get: { shown }, set: {
            customColor = $0
        }), showsAlpha: true, editsStoredColor: layer != nil,
                  chipSize: CGSize(width: OptionMetrics.height - 4, height: OptionMetrics.height - 4),
                  isPresented: $pickerOpen, onCommit: {
            if let customColor {
                setBackground(.color(customColor), on: layer?.id)
                self.customColor = nil
            }
        })
        .environment(\.documentColors, layer == nil ? colors : colors.stored)
        .id(layer?.id)
        .onChange(of: layer?.id) { _, _ in customColor = nil; pickerOpen = false }
        OptionMenu(label: "", selection: Binding(get: {
            customColor != nil || pickerOpen ? .custom : Background(background)
        }, set: { choice in
            if choice == .custom {
                pickerOpen = true
            } else {
                customColor = nil
                setBackground(choice.value(color: background.color), on: layer?.id)
            }
        }), options: Background.allCases, title: \.rawValue, help: "Fill below the artboard’s layers", width: 110)
        OptionDivider()
        Button("Add New Artboard") {
            let fill = layer == nil ? ArtboardTools.backgroundFromInterface(background, in: session.document) : background
            session.addArtboard(size: size, background: fill)
        }
            .buttonStyle(OptionButtonStyle())
            .help("Add a board at the current size")
    }

    private func setSize(_ size: IntSize, on id: LayerID?) {
        if let id { session.resizeArtboard(id, to: size) }
        else { session.options.artboard.size = size }
    }

    private func setBackground(_ background: Artboard.Background, on id: LayerID?) {
        if let id { session.setArtboardBackground(id, to: background) }
        else { session.options.artboard.background = background }
    }
}
