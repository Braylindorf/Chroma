import ChromaCore
import Foundation

/// Versioned layer descriptor for a root artboard's geometry and background.
enum PSDArtboardDescriptor {
    static func read(_ body: inout ByteReader, gray: GrayWorkingSpace?) throws -> Artboard? {
        let descriptor = try PSDDescriptor.readVersioned(&body)
        guard let bounds = descriptor.object("artboardRect"),
              let left = edge(bounds, "Left"), let top = edge(bounds, "Top "),
              let right = edge(bounds, "Rght"), let bottom = edge(bounds, "Btom") else { return nil }
        let rect = IntRect(x: left, y: top, width: right - left, height: bottom - top)
        let background: Artboard.Background
        switch descriptor.scalar("artboardBackgroundType") ?? 1 {
        case 1: background = .white
        case 2: background = .black
        case 3: background = .transparent
        case 4:
            guard let rgb = descriptor.object("Clr ").flatMap(PSDAdjustments.rgb) else { return nil }
            background = .color(gray?.chromeColor(rgb) ?? rgb)
        default: return nil
        }
        let board = Artboard(rect: rect, background: background)
        return board.isValid ? board : nil
    }

    private static func edge(_ rect: PSDDescriptor, _ key: String) -> Int? {
        rect.scalar(key).flatMap { Int32(exactly: $0.rounded()) }.map(Int.init)
    }

    static func write(_ board: Artboard, layout: PSDColorLayout) -> Data {
        let rect = board.rect
        let bounds = PSDDescriptor(type: "classFloatRect", entries: [
            ("Top ", .double(Double(rect.minY))), ("Left", .double(Double(rect.minX))),
            ("Btom", .double(Double(rect.maxY))), ("Rght", .double(Double(rect.maxX)))
        ])
        let backgroundType: Double
        switch board.background {
        case .white: backgroundType = 1
        case .black: backgroundType = 2
        case .transparent: backgroundType = 3
        case .color: backgroundType = 4
        }
        let rgb = PSDAdjustments.rgbDescriptor(layout.descriptorColor(board.background.color))
        return PSDDescriptor(type: "artboard", entries: [
            ("artboardRect", .object(bounds)),
            ("guideIndeces", .list([])),
            ("artboardPresetName", .text("")),
            ("Clr ", .object(rgb)),
            ("artboardBackgroundType", .number(backgroundType))
        ]).versionedBytes()
    }
}
