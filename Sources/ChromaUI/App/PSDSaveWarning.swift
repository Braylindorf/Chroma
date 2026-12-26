// The question File ▸ Save and Save As ask before a PSD flattens or leaves out something editable.
import AppKit
import ChromaCore
import ChromaIO

@MainActor
enum PSDSaveWarning {
    enum Choice { case saveChroma, savePSD, cancel }
    typealias Confirm = (EditorSession, URL, [PSDSaveLoss], @escaping (Choice) -> Void) -> Void

    static func present(_ s: EditorSession, url: URL, losses: [PSDSaveLoss], decide: @escaping (Choice) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(url.lastPathComponent)” can't keep everything editable."
        alert.informativeText = explanation(of: losses)
        alert.addButton(withTitle: "Save as Chroma Document…")
        alert.addButton(withTitle: "Save PSD Anyway")
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn: decide(.saveChroma)
            case .alertSecondButtonReturn: decide(.savePSD)
            default: decide(.cancel)
            }
        }
        if let window = SessionWindows.shared.window(for: s) {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    static func explanation(of losses: [PSDSaveLoss]) -> String {
        var sentences: [String] = []
        if losses.contains(.layers) { sentences.append("A Bitmap PSD holds one image, so layers, masks, and effects will be merged.") }
        let layers = [(PSDSaveLoss.text, "text"), (.shapes, "shape"), (.patternFills, "pattern fill")]
            .filter { losses.contains($0.0) }.map(\.1)
        if !layers.isEmpty {
            let names = layers.formatted(.list(type: .and))
            sentences.append("\(names.prefix(1).uppercased())\(names.dropFirst()) layers will become pixels.")
        }
        if losses.contains(.vectorMasks) { sentences.append("Vector masks will become pixel masks.") }
        if losses.contains(.mergedMasks) { sentences.append("Vector and pixel masks on the same layer will merge into one pixel mask.") }
        if losses.contains(.replacedPixelMasks) { sentences.append("Some disabled pixel masks will be replaced by rasterized vector masks.") }
        if losses.contains(.omittedVectorMasks) { sentences.append("Some vector masks will be left out entirely.") }
        for case .omittedPaths(let paths) in losses { sentences.append(explanation(ofOmitted: paths)) }
        let adjustments = losses.compactMap { if case .adjustment(let kind) = $0 { kind.displayName } else { nil } }
        if !adjustments.isEmpty {
            sentences.append("Adjustment layers PSD can't store will be left out: \(adjustments.formatted(.list(type: .and))).")
        }
        return (sentences + ["A Chroma document keeps them all."]).joined(separator: " ")
    }

    private static func explanation(ofOmitted paths: [String]) -> String {
        let limit = "PSD paths can reach up to 128 times the canvas width or height."
        guard paths.count > 1 else {
            return "The path “\(paths.first ?? "")” is too far from the canvas and will be left out. \(limit) Move the path closer to keep it."
        }
        var names = paths.map { "“\($0)”" }
        if names.count > 4 { names.replaceSubrange(3..., with: ["\(paths.count - 3) more"]) }
        return "The paths \(names.formatted(.list(type: .and))) are too far from the canvas and will be left out. \(limit) "
            + "Move the paths closer to keep them."
    }
}
