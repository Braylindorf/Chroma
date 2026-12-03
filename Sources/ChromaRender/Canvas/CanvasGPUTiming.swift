import Synchronization

final class CanvasGPUTiming: Sendable {
    private let canvas = Mutex<Double?>(nil)
    private let refinement = Mutex<Double?>(nil)

    var canvasMilliseconds: Double? { canvas.withLock { $0 } }
    var refinementMilliseconds: Double? { refinement.withLock { $0 } }

    func recordCanvas(_ completion: FrameCompletion) {
        if let seconds = completion.gpuSeconds { canvas.withLock { $0 = seconds * 1_000 } }
    }

    func recordRefinement(_ completion: FrameCompletion) {
        if let seconds = completion.gpuSeconds { refinement.withLock { $0 = seconds * 1_000 } }
    }
}
