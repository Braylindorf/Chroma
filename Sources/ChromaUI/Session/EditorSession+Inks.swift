import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
import CryptoKit
import PrismColorCore

extension EditorSession {
    func fillInks(_ sample: CMYKSample, opacity: Float = 1, preserveTransparency: Bool = false) {
        guard let format = document.inkFormat else { return }
        afterPendingToolEdits {
            let destination = CanvasGestureInput(tool: .paintBucket, format: format, context: self)
            self.fillInks(sample, destination: destination, opacity: opacity, preserveTransparency: preserveTransparency)
        }
    }

    func fillInks(_ sample: CMYKSample, destination: CanvasGestureInput, opacity: Float, preserveTransparency: Bool) {
        guard destination.isValid(in: document), let id = destination.layer,
              let format = document.inkFormat, let layer = document.layer(id), layer.canPaint, document.isEffectivelyVisible(id),
              layer.inkRaster != nil, destination.target == .pixels else { showMessage("Choose an unlocked CMYK pixel layer."); return }
        guard opacity > 0 else { return }
        let locked = preserveTransparency || layer.locks.contains(.transparency)
        let selection = destination.selection
        let rect = (selection?.bounds ?? document.bounds).intersection(document.bounds)
        func fill() {
            perform("Fill") { d in
                d.updateLayer(layer.id) {
                    $0.withInks { raster in
                        if selection == nil, !locked, opacity == 1, sample.alpha == format.maximum {
                            raster.fill(rect, with: sample)
                        } else {
                            raster.paintFill(rect, sample: sample, opacity: opacity, selection: selection, locked: locked, erase: false)
                        }
                    }
                }
            }
        }
        recordingPaint(.ink(sample), fill)
    }
}

extension EditorSession {
    func assignInkProfile(_ profile: CMYKProfile) {
        guard document.inkFormat != nil else { return }
        perform("Assign Profile") { $0.cmykProfile = profile }
        invalidate(nil)
    }

    func convertInks(profile: CMYKProfile, format: CMYKFormat, settings: InkConversionSettings = .init(), flattenedCopy: Bool = false) {
        let action = document.colorMode == .cmyk ? "Convert to Profile" : "Convert Mode"
        runDocumentConversion(action, convert: { original in
            var input = original
            if flattenedCopy {
                if original.exact16BitEditingUnavailableReason != nil {
                    let composite = try Compositor.exportSource(for: original)
                    let raster = try composite.rasterizingTransfer(from: original.colorProfile, to: original.colorProfile,
                                                                   format: .rgba32f, settings: settings)
                    input.layers = [Layer(name: "Background", content: .pixels(raster))]
                    input.pixelFormat = .rgba16u // Keep the native profile route for the Float32 composite.
                } else {
                    let flat = try Compositor().sample(original, in: original.bounds)
                    input.layers = [Layer.pixels("Background", buffer: flat, format: original.pixelFormat)]
                }
                input.setActiveLayer(input.layers[0].id)
            }
            return try input.convertedInks(profile: profile, format: format, settings: settings)
        }, flattenedCopy: flattenedCopy, supportsExact16: true, onUnsupportedLayer: { name in
            let alert = NSAlert()
            alert.messageText = "Convert a flattened copy?"
            alert.informativeText = "“\(name)” uses a feature unavailable in CMYK. A flattened copy preserves the visible image and keeps this document open."
            alert.addButton(withTitle: "Create Flattened Copy")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { self.convertInks(profile: profile, format: format, settings: settings, flattenedCopy: true) }
        })
    }

    @discardableResult
    func runDocumentConversion(_ action: String, convert: @escaping @Sendable (Document) throws -> Document,
                          flattenedCopy: Bool = false, supportsExact16: Bool = false, allowsExact16Assignment: Bool = false,
                          onUnsupportedLayer: ((String) -> Void)? = nil) -> Task<Void, Never>? {
        startDocumentConversion(action, prepare: { (try convert($0), nil) }, flattenedCopy: flattenedCopy,
                                supportsExact16: supportsExact16, allowsExact16Assignment: allowsExact16Assignment,
                                imageTransfer: false, onUnsupportedLayer: onUnsupportedLayer)
    }

    @discardableResult
    func runImageTransfer(_ action: String, prepare: @escaping @Sendable (Document) throws -> (Document, String?)) -> Task<Void, Never>? {
        startDocumentConversion(action, prepare: prepare, flattenedCopy: false, supportsExact16: true,
                                allowsExact16Assignment: false, imageTransfer: true, onUnsupportedLayer: nil)
    }

    private func startDocumentConversion(_ action: String, prepare: @escaping @Sendable (Document) throws -> (Document, String?),
                                         flattenedCopy: Bool, supportsExact16: Bool, allowsExact16Assignment: Bool,
                                         imageTransfer: Bool, onUnsupportedLayer: ((String) -> Void)?) -> Task<Void, Never>? {
        guard !isConvertingMode else { return nil }
        if !supportsExact16, document.exact16BitEditingUnavailableReason != nil {
            guard allowsExact16Assignment else { _ = allowsExact16BitEditing(); return nil }
            // Assign changes only interpretation. Resolve pending edits before reading the live document.
            do { try performImmediately(action) { $0 = try prepare($0).0 } }
            catch { showMessage(error.localizedDescription) }
            return nil
        }
        return prepareConversion(action, imageTransfer: imageTransfer, prepare: prepare, publish: { session, output in
            let (converted, message) = output
            if flattenedCopy { session.app.adopt(converted, name: session.displayName + " CMYK").markNeverSaved() }
            else {
                // The image transfer already projected its inserted layers on the worker.
                session.performImmediately(action, constrainingEdits: !imageTransfer) { $0 = converted }
                if let message { session.showMessage(message) }
            }
        }, onUnsupportedLayer: onUnsupportedLayer)
    }

    /// Uses the transfer command boundary when publishing has a clipboard side effect or can be a no-op.
    @discardableResult
    func prepareImageEdit<Output: Sendable>(_ action: String, prepare: @escaping @Sendable (Document) throws -> Output,
                                             publish: @escaping (EditorSession, Output) throws -> Void) -> Task<Void, Never>? {
        prepareConversion(action, imageTransfer: true, prepare: prepare, publish: publish)
    }

    private func prepareConversion<Output: Sendable>(_ action: String, imageTransfer: Bool, prepare: @escaping @Sendable (Document) throws -> Output,
                                                       publish: @escaping (EditorSession, Output) throws -> Void,
                                                       onUnsupportedLayer: ((String) -> Void)? = nil) -> Task<Void, Never>? {
        guard !isConvertingMode else { return nil }
        isConvertingMode = true
        isTransferringImage = imageTransfer
        (canvasHost as? CanvasNSView)?.endTextEditing(commit: true)
        endPendingToolEdits()
        endPreviewIfNeeded()
        let original = document
        let revision = documentRevision
        let worker = Task.detached(priority: .userInitiated) { try prepare(original) }
        inkConversion = { worker.cancel() }
        let id = UUID()
        let task = Task { [weak self] in
            let result = await worker.result
            guard let self, runningEdit?.id == id else { return }
            afterPendingToolEdits { [self] in
                endRunningEdit()
                guard !worker.isCancelled else { return }
                guard documentRevision == revision, !isPreviewing else {
                    showMessage("The document changed during conversion. Its current edits were kept.")
                    return
                }
                do {
                    try publish(self, result.get())
                } catch CMYKDocumentError.unsupportedLayer(let name) where original.colorMode != .cmyk && onUnsupportedLayer != nil {
                    onUnsupportedLayer?(name)
                } catch { showMessage(error.localizedDescription) }
            }
        }
        runningEdit = RunningEdit(id: id, name: action, task: task)
        return task
    }

    func cancelInkConversion() {
        if let inkConversion { inkConversion() } else { isConvertingMode = false }
    }

    func endRunningEdit() {
        runningEdit = nil
        inkConversion = nil
        isConvertingMode = false
        isTransferringImage = false
    }

    /// Lets go of the running edit without waiting for its worker, which a slow or unreachable file can hold for good.
    /// Whatever the worker still returns is dropped.
    func stopRunningEdit() {
        inkConversion?()
        endRunningEdit()
    }
}

/// An edit on a worker. It is over when `task` ends, after its result was published or refused.
struct RunningEdit {
    let id: UUID
    /// The command as the person knows it, such as Place.
    let name: String
    let task: Task<Void, Never>
}

extension EditorSession {
    func setInk(_ value: CMYKSample, target: ColorTarget) {
        replacePaintInk(value, background: target == .background)
    }

    /// Separates an sRGB color through the document's profile and makes it the swatch's ink recipe.
    /// Returns the recipe, or nil when the document has no inks or the conversion fails (with a message).
    @discardableResult
    func setInk(separating rgb: RGBA, target: ColorTarget) -> CMYKSample? {
        guard let format = document.inkFormat, let profile = document.cmykProfile else { return nil }
        do {
            let ink = try InkPreviewTransforms.for(profile).separating(rgb, format: format)
            setInk(ink, target: target)
            return ink
        } catch {
            showMessage(error.localizedDescription)
            return nil
        }
    }
}

extension AppModel {
    @discardableResult
    func createInkDocument(_ spec: NewDocumentSpec, profile: CMYKProfile) throws -> EditorSession {
        if let reason = DocumentSizeLimit.reason(spec) { throw DocumentSizeLimit.Refusal(errorDescription: reason) }
        let format: CMYKFormat = spec.bitDepth == .sixteen ? .cmyk16 : .cmyk8
        let background: CMYKSample?
        switch spec.background {
        case .white: background = .paper(format)
        case .black: background = .black(format)
        case .transparent: background = nil
        case .custom(let c): background = try profile.separating(c, from: spec.colorProfile, format: format)
        case .backgroundColor: background = try profile.separating(backgroundColor, from: spec.colorProfile, format: format)
        }
        var doc = Document(size: spec.size, resolution: spec.resolution, inkFormat: format, profile: profile, background: background)
        doc.pixelAspectRatio = spec.pixelAspectRatio.isValid ? spec.pixelAspectRatio : .square
        let session = EditorSession(document: doc, name: spec.name, app: self)
        if let background, background.alpha == format.maximum,
           let preview = try? InkPreviewTransforms.for(profile).preview([background], format: format).first {
            session.openingFill = preview.cgColor(in: ColorProfile.sRGB.cgColorSpace)
        }
        return present(session)
    }
}

extension EditorSession {
    func inkReason(_ operation: InkOperation) -> String? {
        Self.reason(operation, exact16: menuFacts.exact16Reason, mode: menuFacts.colorMode, depth: menuFacts.bitDepth)
    }

    static func reason(_ operation: InkOperation, exact16: String?, mode: ColorMode, depth: BitDepth) -> String? {
        if let exact16 {
            if !operation.supportsExact16Raster { return exact16 }
            if operation.readsComposite, mode != .cmyk {
                switch (operation, depth) {
                case (.merge, .thirtyTwo), (.copyMerged, .thirtyTwo):
                    break // Native Float32 compositing can apply word masks without rounding them.
                default:
                    if let reason = Document.exactCompositeReason(mode: mode, depth: depth) { return reason }
                }
            }
        }
        return operation.reason(mode: mode, depth: depth)
    }

    func allows(_ operation: InkOperation) -> Bool {
        if let reason = Self.reason(operation, exact16: document.exact16BitEditingUnavailableReason,
                                    mode: document.colorMode, depth: document.bitDepth) {
            showMessage(reason)
            return false
        }
        return true
    }

    @discardableResult
    func allowsExact16BitEditing() -> Bool {
        guard let reason = document.exact16BitEditingUnavailableReason else { return true }
        showMessage(reason)
        return false
    }

    func applyInkAdjustment(_ adjustment: Adjustment) {
        guard allows(.adjustment(adjustment.kind)), let format = document.inkFormat else { return }
        afterPendingToolEdits { [self] in
            let destination = CanvasGestureInput(tool: .brush, format: format, context: self)
            guard destination.isValid(in: document), let id = destination.layer, let layer = document.layer(id),
                  layer.canPaint, layer.inkRaster != nil, destination.target == .pixels
            else { showMessage("Choose an unlocked CMYK pixel layer."); return }
            do {
                try perform(adjustment.kind.displayName) { doc in
                    let bounds = doc.bounds
                    try doc.updateLayer(id) {
                        try $0.withInks { try $0.apply(adjustment, bounds: bounds, selection: destination.selection) }
                    }
                }
            } catch { showMessage(error.localizedDescription) }
        }
    }
}

/// Two profile-managed previews for the color controls. The document retains the exact ink recipes.
struct InkSwatches: Equatable {
    let foreground, background: CMYKSample
    let foregroundRGB, backgroundRGB: RGBA
    let profile: CMYKProfile
    let format: CMYKFormat
    init(_ front: CMYKSample, _ back: CMYKSample, format: CMYKFormat, profile: CMYKProfile) throws {
        let colors = try InkPreviewTransforms.for(profile).preview([front, back], format: format)
        self.foreground = front
        self.background = back
        self.format = format
        self.profile = profile
        foregroundRGB = colors[0]
        backgroundRGB = colors[1]
    }
}

/// sRGB ⇄ press conversions for one CMYK profile. Building an ICC transform costs far more than
/// converting a color, and the Color panel converts on every drag event, so the pair for the last
/// profile is kept.
final class InkPreviewTransforms {
    private static var last: InkPreviewTransforms?
    private let digest: SHA256.Digest
    private let toScreen: InkColorTransform
    private let toPress: InkColorTransform

    static func `for`(_ profile: CMYKProfile) throws -> InkPreviewTransforms {
        if let last, last.digest == profile.digest { return last }
        let made = try InkPreviewTransforms(profile)
        last = made
        return made
    }

    private init(_ profile: CMYKProfile) throws {
        guard let icc = ColorProfile.sRGB.cgColorSpace.copyICCData() else { throw CMYKColorError.invalidProfile }
        digest = profile.digest
        toScreen = try InkColorTransform(sourceProfile: profile, destinationICC: icc as Data)
        toPress = try InkColorTransform(sourceICC: icc as Data, destinationProfile: profile)
    }

    /// Straight sRGB previews of ink recipes.
    func preview(_ samples: [CMYKSample], format: CMYKFormat) throws -> [RGBA] {
        let divisor = Float(format.maximum)
        let rgb = try toScreen.convert(samples.flatMap { sample in (0..<4).map { Float(sample.ink[$0]) / divisor } })
        return samples.indices.map { i in
            RGBA(r: rgb[i * 3], g: rgb[i * 3 + 1], b: rgb[i * 3 + 2], a: Float(samples[i].alpha) / divisor)
        }
    }

    /// The press separation of a straight sRGB color (as `CMYKProfile.separating` from sRGB).
    func separating(_ rgb: RGBA, format: CMYKFormat) throws -> CMYKSample {
        let inks = try toPress.convert([rgb.r, rgb.g, rgb.b])
        func code(_ v: Float) -> UInt16 { UInt16((clamp(v, 0, 1) * Float(format.maximum)).rounded()) }
        return CMYKSample(ink: SIMD4(code(inks[0]), code(inks[1]), code(inks[2]), code(inks[3])), alpha: code(rgb.a))
    }
}

extension EditorSession {
    func refreshInkSwatches() {
        guard let f = document.inkFormat, let profile = document.cmykProfile else {
            if inkSwatches != nil { inkSwatches = nil }
            return
        }
        let front = document.foregroundInk ?? .black(f), back = document.backgroundInk ?? .paper(f)
        if let old = inkSwatches, old.foreground == front, old.background == back,
           old.format == f, old.profile.digest == profile.digest { return }
        do { inkSwatches = try InkSwatches(front, back, format: f, profile: profile) }
        catch { inkSwatches = nil; showMessage(error.localizedDescription) }
    }

    var activeInkSwatches: InkSwatches? { paintTarget == .pixels ? inkSwatches : nil }

    func swapPaintColors() {
        finishColorSamples()
        guard paintTarget == .pixels, let format = document.inkFormat else { app.swapColors(); return }
        let front = paintInk(format: format), back = paintInk(format: format, background: true)
        replacePaintInk(back, background: false)
        replacePaintInk(front, background: true)
    }

    func resetPaintColors() {
        finishColorSamples()
        guard paintTarget == .pixels, let format = document.inkFormat else { app.resetColors(); return }
        replacePaintInk(.black(format), background: false)
        replacePaintInk(.paper(format), background: true)
    }
}
