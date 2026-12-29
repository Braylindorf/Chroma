// The question Save, Save As and Export ask before writing a PSD with editing limitations.
import AppKit
import ChromaCore
import ChromaIO

@MainActor
struct PSDSaveWarning {
    let url: URL
    let exporting: Bool
    let canSaveNative: Bool

    enum Choice { case saveChroma, savePSD, cancel }
    typealias Confirm = @MainActor (EditorSession, PSDSaveWarning, [PSDSaveLoss], @escaping (Choice) -> Void) -> Void

    /// Save and Export share the decision for each kind of loss in this window.
    static func approve(_ s: EditorSession, url: URL, document: Document, exporting: Bool = false, confirm: Confirm,
                        decide: @escaping (Choice, Document) -> Void) {
        let losses = DocumentIO.psdSaveLosses(in: document, exporting: exporting)
        guard !s.acceptedPSDLosses.isSuperset(of: losses) else {
            decide(.savePSD, document)
            return
        }
        let canSaveNative = DocumentIO.fitsNativeGroupDepth(document)
        let question = PSDSaveWarning(url: url, exporting: exporting, canSaveNative: canSaveNative)
        confirm(s, question, losses) { choice in
            guard choice == .savePSD else { decide(choice, document); return }
            s.acceptedPSDLosses.formUnion(losses.filter {
                switch $0 {
                case .omittedVectorMasks, .omittedEffectOutlines, .replacedPixelMasks, .omittedPaths: false
                default: true
                }
            })
            decide(choice, exporting ? document : DocumentIO.withoutDistantPSDPaths(document))
        }
    }

    static func present(_ s: EditorSession, question: PSDSaveWarning, losses: [PSDSaveLoss], decide: @escaping (Choice) -> Void) {
        let alert = question.warning(losses: losses)
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            decide(question.choice(for: response))
        }
        if let window = SessionWindows.shared.window(for: s), window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func choice(for response: NSApplication.ModalResponse) -> Choice {
        switch response {
        case .alertFirstButtonReturn: canSaveNative ? .saveChroma : .savePSD
        case .alertSecondButtonReturn where canSaveNative: .savePSD
        default: .cancel
        }
    }

    func warning(losses: [PSDSaveLoss]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if losses.allSatisfy({ $0 == .layerCount || $0 == .groupDepth }) {
            alert.messageText = "“\(url.lastPathComponent)” may open differently in other apps."
        } else {
            alert.messageText = "“\(url.lastPathComponent)” can't keep everything editable."
        }
        let format = url.pathExtension.lowercased() == "psb" ? "PSB" : "PSD"
        alert.informativeText = Self.explanation(of: losses, format: format, canSaveNative: canSaveNative)
        if canSaveNative { alert.addButton(withTitle: "Save as Chroma Document…") }
        alert.addButton(withTitle: exporting ? "Export \(format) Anyway" : "Save \(format) Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    static func explanation(of losses: [PSDSaveLoss], format: String = "PSD", canSaveNative: Bool = true) -> String {
        var sentences: [String] = []
        if losses.contains(.layerCount) {
            sentences.append("With more than 8,000 layers and groups, other apps may open only the merged image.")
        }
        if losses.contains(.groupDepth) {
            sentences.append("With more than 10 nested groups, other apps may move layers out of their groups.")
        }
        if losses.contains(.layers) { sentences.append("A Bitmap \(format) holds one image, so layers, masks, and effects will be merged.") }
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
        if losses.contains(.omittedEffectOutlines) {
            sentences.append("Some shape outlines will be lost. Strokes and other effects may look different.")
        }
        for case .omittedPaths(let paths) in losses { sentences.append(explanation(ofOmitted: paths, format: format)) }
        let adjustments = losses.compactMap { if case .adjustment(let kind) = $0 { kind.displayName } else { nil } }
        if !adjustments.isEmpty {
            sentences.append("Adjustment layers \(format) can't store will be left out: \(adjustments.formatted(.list(type: .and))).")
        }
        if losses.contains(.earlierFormulas) {
            sentences.append("Adjustment layers that use an earlier formula will look different, because \(format) can't store that setting.")
        }
        if losses.contains(.translucentFills) {
            sentences.append("Effects on translucent solid colors may look different, because \(format) stores the transparency as Opacity.")
        }
        if canSaveNative { sentences.append("A Chroma document keeps them all.") }
        return sentences.joined(separator: " ")
    }

    private static func explanation(ofOmitted paths: [String], format: String) -> String {
        let limit = "\(format) paths can reach up to 128 times the canvas width or height."
        guard paths.count > 1 else {
            return "The path “\(paths.first ?? "")” is too far from the canvas and will be left out. \(limit) Move the path closer to keep it."
        }
        var names = paths.map { "“\($0)”" }
        if names.count > 4 { names.replaceSubrange(3..., with: ["\(paths.count - 3) more"]) }
        return "The paths \(names.formatted(.list(type: .and))) are too far from the canvas and will be left out. \(limit) "
            + "Move the paths closer to keep them."
    }
}
