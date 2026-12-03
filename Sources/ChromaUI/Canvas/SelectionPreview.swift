// A selection that a dialog is still working on, shown on the canvas without being the document's.
import ChromaCore
import ChromaRender
import ChromaTools
import CoreVideo
import IOSurface

/// What the canvas shows in place of the document's selection outline while a dialog offers a new selection
/// (`EditorSession.selectionPreview`). It is display only: the document, its selection and its history don't change.
nonisolated final class SelectionPreview: Sendable {
    enum Style: CaseIterable, Sendable {
        case none, edges, overlay, mask

        var title: String {
            switch self {
            case .none: "None"
            case .edges: "Selection edges"
            case .overlay: "Red overlay"
            case .mask: "Grayscale mask"
            }
        }
    }

    /// Outlined as the document's selection is.
    let edges: Selection?
    /// Covers the canvas from corner to corner, under the tool's marks.
    let image: IOSurface?

    /// The longest side of `image`. The canvas scales it to the document.
    static let maxSide = 4096

    /// Nil when there is nothing to show. Reads the whole mask, so call it off the main thread.
    init?(_ selection: Selection, style: Style) {
        switch style {
        case .none: return nil
        case .edges:
            edges = selection
            image = nil
        case .overlay, .mask:
            let mask = SelectionOps.downsampledMask(selection, maxSide: Self.maxSide).mask
            guard let surface = Self.surface(mask, colors: style == .mask ? Self.grays : Self.reds) else { return nil }
            edges = nil
            image = surface
        }
    }

    /// BGRA for each coverage: white is selected.
    private static let grays = (0...255).map { UInt32(0xFF00_0000) | UInt32($0) * 0x01_0101 }

    /// Associated BGRA for each coverage: what isn't selected is tinted.
    private static let reds = (0...255).map { coverage -> UInt32 in
        let tint = CanvasStyle.unselectedTint
        let alpha = tint.a * Float(255 - coverage)
        func byte(_ value: Float) -> UInt32 { UInt32((value * alpha).rounded()) }
        return byte(1) << 24 | byte(tint.r) << 16 | byte(tint.g) << 8 | byte(tint.b)
    }

    private static func surface(_ mask: GrayBuffer, colors: [UInt32]) -> IOSurface? {
        guard !mask.size.isEmpty,
              let surface = IOSurface(properties: [.width: mask.width, .height: mask.height, .bytesPerElement: 4,
                                                   .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        for y in 0..<mask.height {
            let row = (surface.baseAddress + y * surface.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in 0..<mask.width { row[x] = colors[Int(mask.data[y * mask.width + x])] }
        }
        return surface
    }
}
