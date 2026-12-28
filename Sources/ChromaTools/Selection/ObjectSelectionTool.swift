import ChromaCore
import CoreGraphics
import Foundation

/// Builds a bounded analysis image on a worker from an immutable document snapshot.
public typealias ForegroundAnalysisSource = @Sendable (Document, IntRect, Int) throws -> (image: CGImage, region: IntRect)

@MainActor
final class ObjectSelectionTool: Tool {
    let id: ToolID = .objectSelection
    private let work = SelectionWork()
    private struct Gesture {
        let checkpoint: SelectionCheckpoint
        let mode: SelectionMode
        let shape: ObjectSelectionShape
        let allLayers: Bool
        let start: CGPoint
        var points: [CGPoint]
        var end: CGPoint

        var geometry: ForegroundSelectionRegion {
            switch shape {
            case .rectangle:
                return .rectangle(CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                         width: abs(start.x - end.x), height: abs(start.y - end.y)))
            case .lasso: return .lasso(points)
            }
        }
    }
    private var gesture: Gesture?
    private var pendingRegion: ForegroundSelectionRegion?

    var isAnalyzing: Bool { work.isRunning }
    var hasPendingState: Bool { gesture != nil || isAnalyzing }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        cancelPending(ctx)
        guard e.location.x.isFinite, e.location.y.isFinite else { return }
        ctx.finishReleasedPaint()
        let options = (e.input?.options ?? ctx.options).selection
        gesture = Gesture(checkpoint: SelectionCheckpoint(ctx),
                          mode: SelectionMode(starting: e.modifiers, fallback: options.mode),
                          shape: options.objectSelectionShape, allLayers: options.objectSelectionSampleAllLayers,
                          start: e.location, points: [e.location], end: e.location)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let shape = gesture?.shape, let end = gesture?.end, end != e.location,
              e.location.x.isFinite, e.location.y.isFinite else { return }
        gesture?.end = e.location
        if shape == .lasso { gesture?.points.append(e.location) }
        ctx.invalidateOverlay()
    }

    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard gesture != nil else { return }
        mouseDragged(e, ctx)
        let drawing = gesture
        gesture = nil
        guard let drawing, drawing.checkpoint == SelectionCheckpoint(ctx) else {
            ctx.invalidateOverlay()
            return
        }
        analyze(drawing.geometry, allLayers: drawing.allLayers, mode: drawing.mode, name: id.displayName, in: ctx)
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        switch gesture?.geometry ?? pendingRegion {
        case .rectangle(let rect): return rect.isEmpty ? [] : [.rect(rect, .dashed)]
        case .lasso(let points): return points.count < 2 ? [] : [.path(closedPath(points), .dashed)]
        case nil: return []
        }
    }

    func selectSubject(in ctx: any ToolContext) {
        cancelPending(ctx)
        ctx.finishReleasedPaint()
        analyze(.rectangle(ctx.document.bounds.cgRect), allLayers: true, mode: .replace,
                name: "Select Subject", in: ctx)
    }

    func commitPending(_ ctx: any ToolContext) { cancelPending(ctx) }

    /// Escape cancels the gesture under the pointer and any work still building.
    func keyDown(_ key: ToolKey, modifiers _: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        gesture = nil
        pendingRegion = nil
        if isAnalyzing {
            work.cancel()
            ctx.setForegroundAnalysisInProgress(false)
        }
        ctx.invalidateOverlay()
    }

    private func analyze(_ geometry: ForegroundSelectionRegion, allLayers: Bool, mode: SelectionMode,
                         name: String, in ctx: any ToolContext) {
        ctx.invalidateOverlay()
        guard ctx.allowsNewSelection(), let region = geometry.bounds(in: ctx.document.bounds) else { return }
        guard let source = ctx.foregroundAnalysisSource() else {
            ctx.showMessage("Foreground analysis is unavailable.")
            return
        }
        var snapshot = ctx.document
        let base = snapshot.selection
        snapshot.selection = nil
        if !allLayers {
            guard var layer = snapshot.activeLayer else {
                ctx.showMessage("Choose a layer or turn on Sample All Layers.")
                return
            }
            guard let path = snapshot.indexPath(of: layer.id),
                  path.indices.allSatisfy({ snapshot.layer(at: Array(path.prefix($0 + 1)))?.isVisible == true }) else {
                ctx.showMessage("Show the active layer or turn on Sample All Layers.")
                return
            }
            guard layer.kind != .adjustment else {
                ctx.showMessage("Choose a layer with visible content or turn on Sample All Layers.")
                return
            }
            layer.isClippingMask = false
            snapshot.layers = [layer]
        }
        let document = snapshot
        let request = ForegroundMaskRequest()
        pendingRegion = name == id.displayName ? geometry : nil
        ctx.setForegroundAnalysisInProgress(true)
        ctx.invalidateOverlay()
        work.start(in: ctx, on: .vision, onCancel: request.cancel) {
            let input = try source(document, region, 1024)
            guard let coverage = try request.coverage(in: input.image) else { return .noForeground }
            let incoming = try geometry.selection(from: coverage, represented: input.region, clipped: region,
                                                  canvas: document.size)
            guard !incoming.isEmpty else { return .noForeground }
            let result = SelectionGesture.combine(incoming, with: base, mode: mode)
            return .comparing(result, with: base)
        } completion: { [weak self] outcome, ctx in
            self?.pendingRegion = nil
            ctx.setForegroundAnalysisInProgress(false)
            switch outcome {
            case .success(.replace(let result)): SelectionGesture.publish(result, in: ctx, name: name)
            case .success(.noForeground): ctx.showMessage("No foreground object was found.")
            case .failure(let error) where !(error is CancellationError):
                ctx.showMessage("Foreground analysis failed. \(error.localizedDescription)")
            default: break
            }
            ctx.invalidateOverlay()
        }
    }
}
