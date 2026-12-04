import ChromaCore
import CoreGraphics

/// Type ▸ Create Work Path and Type ▸ Convert to Shape, for the one selected text layer.
package enum TypeConversion: CaseIterable, Sendable {
    /// The letters' outlines replace the Work Path. The layer stays as it is.
    case workPath
    /// The layer's content becomes a shape of the letters' outlines in their color.
    case shape

    /// What a text's letters allow, whichever layer holds them. Finding out lays the text out, so keep the answer
    /// while the text is the same.
    package struct Letters: Equatable, Sendable {
        fileprivate let outlineReason: String?
        fileprivate let colorReason: String?

        package init(_ text: TextContent) { self.init(Result { () throws(TextOutline.Failure) in try TextOutline(text) }) }

        fileprivate init(_ result: Result<TextOutline, TextOutline.Failure>) {
            switch result {
            case .success(let outline):
                outlineReason = nil
                colorReason = outline.colors.count > 1 ? "The letters have different colors, and a shape has one fill." : nil
            case .failure(let failure):
                colorReason = nil
                outlineReason = switch failure {
                case .empty: "The text layer has no visible letters."
                case .missingFont(let name): "“\(name)” isn't installed, so its letters have no outlines."
                case .noOutline(let character): "“\(character)” has no outline to convert."
                case .tooManyAnchors: "The text has too many letters to convert. Split it into smaller text layers."
                case .outOfRange: "The text is outside the supported range."
                }
            }
        }
    }

    /// Why the command can't run (nil: it can). `letters` answers for the text when nothing else stands in the way;
    /// nil there leaves the letters out, as the menu does while the text is being edited.
    package func unavailableReason(in document: Document, letters: (TextContent) -> Letters?) -> String? {
        if self == .shape, let reason = PathOps.ShapeAvailability.modeReason(mode: document.colorMode, depth: document.bitDepth) {
            return reason
        }
        guard let (layer, text) = Self.target(in: document) else { return "Select one text layer." }
        // A path leaves the layer alone, so only the shape needs it unlocked.
        if self == .shape, layer.locks.contains(.pixels) { return "“\(layer.name)” is locked." }
        guard let letters = letters(text) else { return nil }
        return letters.outlineReason ?? (self == .shape ? letters.colorReason : nil)
    }

    private static func target(in document: Document) -> (layer: Layer, text: TextContent)? {
        guard let layer = document.activeLayer, document.selectedLayerIDs.allSatisfy({ $0 == layer.id }),
              case .text(let text, _) = layer.content else { return nil }
        return (layer, text)
    }

    /// Runs the command as one history step, or shows why it can't.
    @MainActor package func run(in ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        var outline: TextOutline?
        let reason = unavailableReason(in: ctx.document) { text in
            let result = Result { () throws(TextOutline.Failure) in try TextOutline(text) }
            outline = try? result.get()
            return Letters(result)
        }
        if let reason { ctx.showMessage(reason); return }
        guard let outline, let (layer, _) = Self.target(in: ctx.document) else { return }
        switch self {
        case .workPath: Self.createWorkPath(outline, in: ctx)
        case .shape: Self.convert(layer, to: outline, in: ctx)
        }
    }

    @MainActor private static func createWorkPath(_ letters: TextOutline, in ctx: any ToolContext) {
        let path = VectorPath(name: "Work Path", subpaths: letters.outline.subpaths)
        // The same letters again change nothing.
        if let current = ctx.document.workPath, current.id == ctx.document.activePathID, current.subpaths == path.subpaths { return }
        ctx.document.editPath(path)
        ctx.commit("Create Work Path")
        ctx.invalidateOverlay()
    }

    @MainActor private static func convert(_ layer: Layer, to letters: TextOutline, in ctx: any ToolContext) {
        guard let color = letters.colors.first else { return }
        // Antialiased also for type that isn't: without it a filled outline covers every pixel it touches, which makes
        // small letters twice as heavy as the same type.
        let shape = ShapeContent(kind: .cubicPath(letters.outline), rect: .zero, fill: color)
        let raster = ShapeRenderer.render(shape, colorSpace: ctx.document.colorSpace,
                                          format: ctx.document.vectorRasterFormat(layer.id), retaining: layer.raster)
        ctx.document.updateLayer(layer.id) { $0.content = .shape(shape, rendered: raster) }
        ctx.commit("Convert to Shape")
        // Effects and masks reach past the letters, so the compositor needs the layer's whole area.
        ctx.invalidate(nil)
    }
}
