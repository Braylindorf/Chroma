// What Select and Mask's preview shows: the brush strokes with their own undo, and the pictures worked out off the main
// thread. An overview of the whole document comes first. The part on screen is then read at the size it is shown.
import ChromaCore
import ChromaRender
import ChromaTools
import CoreGraphics
import Foundation
import Observation

/// The dialog's brush strokes and view. It lives as long as the dialog is open.
@Observable
@MainActor
final class SelectAndMaskPreviewModel {
    // MARK: Brush

    static let diameters = 1.0...5000.0
    var diameter = 100.0

    private(set) var strokes: [SelectionEdgeStroke] = []
    /// Changes with the strokes, so a picture can say which of them it shows.
    private(set) var strokesRevision = 0
    /// The last revision that came from Undo, Redo or Clear rather than from a new stroke.
    private(set) var strokesResetRevision = 0
    private var undoStates: [[SelectionEdgeStroke]] = []
    private var redoStates: [[SelectionEdgeStroke]] = []
    var canUndo: Bool { !undoStates.isEmpty }
    var canRedo: Bool { !redoStates.isEmpty }

    func add(_ stroke: SelectionEdgeStroke) {
        undoStates.append(strokes)
        redoStates = []
        strokes.append(stroke)
        strokesRevision += 1
    }

    /// One step, which Undo takes back.
    func clearStrokes() {
        guard !strokes.isEmpty else { return }
        undoStates.append(strokes)
        redoStates = []
        replaceStrokes([])
    }

    func undo() {
        guard let previous = undoStates.popLast() else { return }
        redoStates.append(strokes)
        replaceStrokes(previous)
    }

    func redo() {
        guard let next = redoStates.popLast() else { return }
        undoStates.append(strokes)
        replaceStrokes(next)
    }

    private func replaceStrokes(_ next: [SelectionEdgeStroke]) {
        strokes = next
        strokesRevision += 1
        strokesResetRevision = strokesRevision
    }

    func stepDiameter(up: Bool) {
        diameter = clamp(EditorSession.brushDiameter(diameter, steppedUp: up).rounded(), Self.diameters.lowerBound, Self.diameters.upperBound)
    }

    // MARK: View

    /// Display pixels per document pixel, at the moment and with the whole picture in view.
    var zoom = 1.0
    var fitZoom = 1.0
    /// The part on screen, once the view has settled.
    var detailRequest: SelectAndMaskDetailRequest?
    @ObservationIgnored weak var canvas: SelectAndMaskCanvas?
}

/// An area of the document reduced by a whole factor, in the reduced pixels.
nonisolated struct SelectAndMaskDetailRequest: Equatable, Sendable {
    var factor: Int
    var area: IntRect

    var documentRect: CGRect { area.cgRect.applying(CGAffineTransform(scaleX: CGFloat(factor), y: CGFloat(factor))) }

    static func grid(of size: IntSize, factor: Int) -> IntRect {
        IntRect(x: 0, y: 0, width: (size.width + factor - 1) / factor, height: (size.height + factor - 1) / factor)
    }

    /// What to read to show `visible` at `scale` display pixels per document pixel, with a little around it for panning.
    init(visible: CGRect, scale: Double, document: IntSize) {
        // The same choice as the canvas: a picture up to a third smaller than shown, never less than half its size.
        factor = 1
        while scale * Double(factor) < 2.0 / 3 && factor < Tile.size { factor *= 2 }
        let padded = visible.insetBy(dx: -visible.width / 8, dy: -visible.height / 8)
        area = IntRect(enclosing: padded.applying(CGAffineTransform(scaleX: 1 / CGFloat(factor), y: 1 / CGFloat(factor))))
            .intersection(Self.grid(of: document, factor: factor))
    }
}

nonisolated struct SelectAndMaskSettings: Sendable {
    var refinement: SelectionRefinement
    var strokes: SelectionEdgeStrokes
    var colorAmount: Double
    var showsBand: Bool
}

/// A refined part of the document, ready to be shown in any view mode.
nonisolated struct SelectAndMaskPicture: Sendable {
    /// Where it belongs in the document.
    let area: CGRect
    let image: CGImage
    let mask: CGImage?
    let band: CGImage?
}

/// What every preview of one document, selection and output starts from.
nonisolated struct SelectAndMaskSource: Sendable {
    let document: Document
    let selection: Selection
    /// The whole document at no more than `CompositeSampler.previewSide` pixels.
    let overview: Selection
    let scale: Double
    let image: CGImage

    init(_ document: Document, selection: Selection, output: SelectAndMaskOutput) throws {
        let small = SelectionOps.downsampledMask(selection, maxSide: CompositeSampler.previewSide)
        try Task.checkCancellation()
        let guide = SelectAndMaskWork.guideDocument(document, output: output)
        let sample = try Compositor().foregroundAnalysisImage(guide, in: guide.bounds, maxDimension: CompositeSampler.previewSide)
        let mask = Selection(mask: small.mask)
        // The analysis reader can align native ink previews to a padded sampling rectangle.
        let region = IntRect(x: Int((Double(sample.region.x) * small.scale).rounded()),
                             y: Int((Double(sample.region.y) * small.scale).rounded()),
                             width: max(1, Int((Double(sample.region.width) * small.scale).rounded())),
                             height: max(1, Int((Double(sample.region.height) * small.scale).rounded())))
        image = try SelectionOps.decontaminatedPreview(sample.image, region: region, selection: mask,
                                                       refinement: SelectionRefinement(), amount: 0)
        self.document = guide
        self.selection = selection
        overview = mask
        scale = small.scale
    }

    func overviewPicture(_ settings: SelectAndMaskSettings) throws -> SelectAndMaskPicture {
        let refinement = settings.refinement.scaled(by: scale), strokes = settings.strokes.scaled(by: scale)
        let canvas = overview.mask.bounds
        let result = try SelectionOps.refine(overview, refinement, strokes: strokes, guide: { _ in (image, canvas) },
                                             showEdge: settings.showsBand)
        let colored = try SelectionOps.decontaminatedPreview(image, region: canvas, selection: result.selection, refinement: refinement,
                                                             strokes: strokes, amount: settings.colorAmount)
        return SelectAndMaskPicture(area: document.bounds.cgRect, image: colored, mask: ImageSampling.grayImage(result.selection.mask),
                                    band: result.band.flatMap(ImageSampling.grayImage))
    }
}

/// Reads and refines the part of the document on screen at the size it is shown. It keeps what it read, so a new setting
/// or stroke costs the refinement alone.
actor SelectAndMaskDetail {
    private let source: SelectAndMaskSource
    private let compositor = Compositor()
    private var reduced: (factor: Int, selection: Selection)?
    private var pictures: [IntRect: (image: CGImage, region: IntRect)] = [:]
    private var pictureBytes = 0
    private var distant: (image: CGImage, region: IntRect)?
    /// Past this, the pictures read so far are dropped.
    private static let pictureLimit = 96 << 20

    init(_ source: SelectAndMaskSource) { self.source = source }

    func picture(_ request: SelectAndMaskDetailRequest, _ settings: SelectAndMaskSettings) throws -> SelectAndMaskPicture {
        let factor = request.factor
        if reduced?.factor != factor {
            reduced = (factor, factor == 1 ? source.selection : SelectionOps.reduced(source.selection, by: factor))
            pictures = [:]
            pictureBytes = 0
        }
        try Task.checkCancellation()
        guard let selection = reduced?.selection else { throw CancellationError() }
        let refinement = settings.refinement.scaled(by: 1 / Double(factor)), strokes = settings.strokes.scaled(by: 1 / Double(factor))
        let reach = settings.colorAmount > 0 ? SelectionOps.colorReach(refinement, strokes) : 0
        let area = request.area.insetBy(dx: -reach, dy: -reach).intersection(selection.mask.bounds)
        let result = try SelectionOps.refine(selection, refinement, strokes: strokes, in: area,
                                             guide: { try self.read($0, factor: factor) },
                                             overview: { _ in try self.readDistant(factor: factor) }, showEdge: settings.showsBand)
        let photo = try read(area, factor: factor)
        let colored = try SelectionOps.decontaminatedPreview(photo.image, region: photo.region.offsetBy(dx: -area.x, dy: -area.y),
                                                             selection: result.selection, refinement: refinement, strokes: strokes,
                                                             amount: settings.colorAmount)
        let part = request.area.offsetBy(dx: -area.x, dy: -area.y)
        func shown(_ mask: GrayBuffer) -> CGImage? { ImageSampling.grayImage(part == mask.bounds ? mask : mask.cropped(to: part)) }
        return SelectAndMaskPicture(area: request.documentRect, image: colored.cropping(to: part.cgRect) ?? colored,
                                    mask: shown(result.selection.mask), band: result.band.flatMap(shown))
    }

    private func read(_ region: IntRect, factor: Int) throws -> (image: CGImage, region: IntRect) {
        if let picture = pictures[region] { return picture }
        let wanted = IntRect(x: region.x * factor, y: region.y * factor, width: region.width * factor, height: region.height * factor)
        let sample = try compositor.foregroundAnalysisImage(source.document, in: wanted, maxDimension: max(region.width, region.height))
        let picture = (image: sample.image, region: Self.reduce(sample.region, by: factor))
        let bytes = sample.image.bytesPerRow * sample.image.height
        if pictureBytes + bytes > Self.pictureLimit {
            pictures = [:]
            pictureBytes = 0
        }
        pictures[region] = picture
        pictureBytes += bytes
        return picture
    }

    private func readDistant(factor: Int) throws -> (image: CGImage, region: IntRect) {
        let picture = try distant ?? compositor.foregroundAnalysisImage(source.document, in: source.document.bounds,
                                                                        maxDimension: SelectAndMaskWork.distantPictureSide)
        distant = picture
        return (picture.image, Self.reduce(picture.region, by: factor))
    }

    private static func reduce(_ region: IntRect, by factor: Int) -> IntRect {
        let x = floorDiv(region.minX, factor), y = floorDiv(region.minY, factor)
        return IntRect(x: x, y: y, width: max(1, -floorDiv(-region.maxX, factor) - x), height: max(1, -floorDiv(-region.maxY, factor) - y))
    }
}

/// How a refined picture is shown.
nonisolated struct SelectAndMaskStyle: Equatable, Sendable {
    enum Mode: String, CaseIterable, Hashable, Sendable {
        case overlay, onBlack, onWhite, blackAndWhite
        var title: String {
            switch self {
            case .overlay: "Overlay"
            case .onBlack: "On Black"
            case .onWhite: "On White"
            case .blackAndWhite: "Black & White"
            }
        }
    }

    var mode: Mode
    /// Of the overlay or the backdrop.
    var opacity: Double
    /// The detection band takes the place of the picture.
    var showsBand: Bool

    func draw(_ picture: SelectAndMaskPicture, overlay: CGColor) -> CGImage? {
        guard let mask = showsBand ? picture.band : picture.mask,
              let context = CGContext(data: nil, width: mask.width, height: mask.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: ColorProfile.sRGB.cgColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let frame = CGRect(x: 0, y: 0, width: mask.width, height: mask.height)
        if showsBand || mode == .blackAndWhite {
            context.draw(mask, in: frame)
            return context.makeImage()
        }
        context.draw(picture.image, in: frame)
        context.setAlpha(opacity)
        if mode == .overlay {
            guard let data = mask.dataProvider?.data as Data?,
                  let unselected = ImageSampling.grayImage(GrayBuffer(width: mask.width, height: mask.height, data: data.map { 255 - $0 }))
            else { return nil }
            context.clip(to: frame, mask: unselected)
            context.setFillColor(overlay)
            context.fill(frame)
        } else {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setAlpha(1)
            context.setFillColor(gray: mode == .onBlack ? 0 : 1, alpha: 1)
            context.fill(frame)
            context.clip(to: frame, mask: mask)
            context.draw(picture.image, in: frame)
            context.endTransparencyLayer()
        }
        return context.makeImage()
    }
}

extension SelectAndMaskPreviewModel {
    /// Runs `work` off the main thread and cancels it with the calling task.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
