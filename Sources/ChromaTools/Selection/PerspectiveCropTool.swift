import ChromaCore
import CoreGraphics
import Dispatch
import Foundation
import Synchronization

struct PerspectiveCropError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

@MainActor
final class PerspectiveCropTool: Tool {
    let id: ToolID = .perspectiveCrop
    private struct Drag {
        let point: CGPoint
        let handle: Int?
        var box = false
    }

    private var corners: [CGPoint] = []
    private var canvas = IntSize.zero
    private var drag: Drag?
    private var job: PerspectiveCropJob?
    private var checkpoint: SelectionCheckpoint?

    var hasPendingState: Bool { !corners.isEmpty || drag != nil || job != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if job != nil { return }
        dropStaleFrame(ctx)
        guard available(in: ctx) else { return }
        let point = bounded(event.location, in: ctx.document.size)
        canvas = ctx.document.size
        let handle = corners.count == 4 ? BoxHandles.hit(point, among: corners, zoom: ctx.viewport.zoom) : nil
        if corners.count == 4, handle == nil { return }
        if corners.count < 4 { corners.append(point) }
        drag = Drag(point: point, handle: handle)
        ctx.invalidateOverlay()
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        guard var drag else { return }
        let point = bounded(event.location, in: canvas)
        if let handle = drag.handle {
            let current = corners[handle]
            corners[handle] = point
            if ImageMapping(rectifying: corners, to: IntRect(x: 0, y: 0, width: 1, height: 1)) == nil {
                corners[handle] = current
            }
        } else if drag.box || (corners.count == 1 && point.distance(to: drag.point) * ctx.viewport.zoom >= 3) {
            let rect = boundingRect([point, drag.point])
            if rect.width >= 1, rect.height >= 1 {
                corners = rect.corners
                drag.box = true
                self.drag = drag
            }
        }
        ctx.invalidateOverlay()
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard drag != nil else { return }
        mouseDragged(event, ctx)
        drag = nil
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        dropStaleFrame(ctx)
        guard !corners.isEmpty else { return [] }
        guard corners.count == 4, let geometry = geometry(ctx.options.selection) else {
            let path = CGMutablePath()
            path.addLines(between: corners)
            return [.path(path, .dashed), .handles(corners)]
        }
        var result: [OverlayItem] = [.path(cropShield(corners, canvas: IntRect(size: canvas)), .shield),
                                     .path(closedPath(corners), .dashed), .handles(corners),
                                     .label(geometryLabel(geometry.size.cgSize), at: corners[2])]
        if ctx.options.selection.perspectiveShowGrid {
            let path = CGMutablePath()
            for fraction in [1.0 / 3, 2.0 / 3] {
                let w = Double(geometry.size.width), h = Double(geometry.size.height)
                for (a, b) in [(CGPoint(x: w * fraction, y: 0), CGPoint(x: w * fraction, y: h)),
                               (CGPoint(x: 0, y: h * fraction), CGPoint(x: w, y: h * fraction))] {
                    path.move(to: geometry.mapping.point(a))
                    path.addLine(to: geometry.mapping.point(b))
                }
            }
            result.append(.path(path, .accent))
        }
        return result
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        switch key {
        case .escape: cancelPending(ctx)
        case .return: startCrop(ctx)
        case .delete where job == nil: cancelPending(ctx)
        default: return false
        }
        return true
    }

    func commitPending(_ ctx: any ToolContext) {
        startCrop(ctx)
        finishReleased(ctx)
    }

    func resolvePendingBeforeCommand(removing _: Set<LayerID>, _ ctx: any ToolContext) { finishReleased(ctx) }
    func deactivate(_ ctx: any ToolContext) { finishReleased(ctx) }

    /// Disclosure changes the checkpoint. Keep a frame the user has not submitted yet.
    func finishSubmittedCrop(_ ctx: any ToolContext) {
        if let job { job.wait(); publish(job, ctx) }
    }

    func cancelPending(_ ctx: any ToolContext) {
        job?.cancel()
        job = nil
        checkpoint = nil
        resetFrame()
        ctx.invalidateOverlay()
    }

    private func startCrop(_ ctx: any ToolContext) {
        dropStaleFrame(ctx)
        guard job == nil, !corners.isEmpty, available(in: ctx) else { return }
        guard let geometry = geometry(ctx.options.selection),
              let mapping = ImageMapping(rectifying: corners, to: IntRect(size: geometry.size)) else {
            ctx.showMessage("Draw a box or place four convex crop corners first.")
            return
        }
        drag = nil
        ctx.finishReleasedPaint()
        let document = ctx.document
        let corners = corners
        let options = ctx.options.selection
        let resolution = options.perspectiveResolution > 0 ? options.perspectiveResolution : document.resolution
        let operation: PerspectiveCropJob.Operation = { shouldContinue in
            try ImageOps.perspectiveCrop(document, corners: corners, size: geometry.size, resolution: resolution,
                                         interpolation: options.interpolation, shouldContinue: shouldContinue)
        }
        if document.bounds.area <= 65_536 && geometry.size.area <= 65_536 && document.allLayers.count < 12 {
            complete(Result { try operation { true } }, mapping: mapping, ctx)
        } else {
            checkpoint = SelectionCheckpoint(ctx)
            job = PerspectiveCropJob(mapping: mapping, operation: operation) { [weak self, weak ctx] job in
                guard let self, let ctx else { return }
                self.publish(job, ctx)
            }
        }
    }

    private func publish(_ job: PerspectiveCropJob, _ ctx: any ToolContext) {
        guard self.job === job else { return }
        self.job = nil
        defer { checkpoint = nil }
        guard checkpoint == SelectionCheckpoint(ctx), let result = job.result else {
            resetFrame()
            ctx.invalidateOverlay()
            return
        }
        complete(result, mapping: job.mapping, ctx)
    }

    private func complete(_ result: Result<PerspectiveCropJob.Output, Error>, mapping: ImageMapping, _ ctx: any ToolContext) {
        defer { ctx.invalidateOverlay() }
        switch result {
        case .success(let (document, notice)):
            let unchanged = mapping.integerTranslation == .zero && document.size == ctx.document.size
                && document.resolution == ctx.document.resolution
            resetFrame()
            guard !unchanged else { return }
            let originalCenter = ctx.viewport.center
            let center = mapping.point(originalCenter)
            ctx.document = document
            ctx.viewport.center = center.x.isFinite && center.y.isFinite
                ? bounded(center, in: document.size) : document.bounds.cgRect.midpoint
            ctx.commit(id.displayName)
            ctx.invalidate(nil)
            if let notice { ctx.showMessage(notice) }
        case .failure(let error):
            ctx.showMessage(error.localizedDescription)
        }
    }

    private func finishReleased(_ ctx: any ToolContext) {
        finishSubmittedCrop(ctx)
        resetFrame()
        ctx.invalidateOverlay()
    }

    private func geometry(_ options: SelectionOptions) -> (size: IntSize, mapping: ImageMapping)? {
        guard corners.count == 4 else { return nil }
        func dimension(_ requested: Double, _ first: Double, _ second: Double) -> Int? {
            let value = requested == 0 ? max(first, second) : requested
            return CropOutput.dimension(value)
        }
        guard let width = dimension(options.perspectiveWidth, corners[0].distance(to: corners[1]), corners[3].distance(to: corners[2])),
              let height = dimension(options.perspectiveHeight, corners[0].distance(to: corners[3]), corners[1].distance(to: corners[2]))
        else { return nil }
        let size = IntSize(width: width, height: height)
        return ImageMapping(source: IntRect(size: size), quad: corners).map { (size, $0) }
    }

    private func available(in ctx: any ToolContext) -> Bool {
        guard let reason = id.unavailableReason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth,
                                                exact16Reason: ctx.document.exact16BitEditingUnavailableReason) else { return true }
        ctx.showMessage(reason)
        return false
    }

    private func bounded(_ point: CGPoint, in size: IntSize) -> CGPoint {
        CGPoint(x: clamp(point.x, 0, Double(size.width)), y: clamp(point.y, 0, Double(size.height)))
    }

    private func dropStaleFrame(_ ctx: any ToolContext) {
        if !corners.isEmpty, canvas != ctx.document.size { resetFrame() }
    }

    private func resetFrame() {
        corners = []
        canvas = .zero
        drag = nil
    }
}

private final class PerspectiveCropJob: Sendable {
    typealias Output = (Document, String?)
    typealias Operation = @Sendable (() -> Bool) throws -> Output
    private static let queue = DispatchQueue(label: "Chroma perspective crop", qos: .userInitiated)
    private let group = DispatchGroup()
    private let storage = Mutex<Result<Output, Error>?>(nil)
    private let cancelled = Atomic(false)
    let mapping: ImageMapping

    init(mapping: ImageMapping, operation: @escaping Operation, notify: @escaping @MainActor @Sendable (PerspectiveCropJob) -> Void) {
        self.mapping = mapping
        Self.queue.async(group: group) { [self] in
            let result = Result { try operation { !self.cancelled.load(ordering: .relaxed) } }
            storage.withLock { $0 = result }
        }
        group.notify(queue: .main) { [self] in MainActor.assumeIsolated { notify(self) } }
    }

    var result: Result<Output, Error>? { storage.withLock { $0 } }
    func cancel() { cancelled.store(true, ordering: .relaxed) }
    func wait() { group.wait() }
}
