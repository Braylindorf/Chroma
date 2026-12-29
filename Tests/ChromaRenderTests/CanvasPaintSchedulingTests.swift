import AppKit
import ChromaCore
@testable import ChromaRender
import MetalKit
import Synchronization
import Testing

/// Stall only the canvas worker. The main actor keeps publishing paint while the layer is busy.
private final class GatedPaintLayer: CAMetalLayer {
    private let attempts = Mutex<Int?>(nil)
    let failThird = Atomic(false)
    private let permit = DispatchSemaphore(value: 0)

    var requests: Int { attempts.withLock { $0 ?? 0 } }
    func arm() { attempts.withLock { $0 = 0 } }
    func allow() { permit.signal() }

    override func nextDrawable() -> CAMetalDrawable? {
        let index = attempts.withLock { count in
            guard let previous = count else { return 0 }
            count = previous + 1
            return previous + 1
        }
        if (1...3).contains(index), permit.wait(timeout: .now() + 30) == .timedOut { return nil }
        if index == 3 && failThird.load(ordering: .relaxed) { return nil }
        return super.nextDrawable()
    }
}

enum PaintWaitCase: CaseIterable { case standard, overlap, noElapsedTime, noFurtherInput, acquireFailed, hide }

@MainActor @Test(.serialized, arguments: PaintWaitCase.allCases)
func paintArrivingDuringDrawableWaitReachesTheSameSubmission(_ scenario: PaintWaitCase) async throws {
    _ = NSApplication.shared
    let rect = NSRect(x: 0, y: 0, width: 128, height: 128)
    let view = MTKView(frame: rect, device: MetalContext.shared.device)
    let layer = GatedPaintLayer()
    view.layer = layer
    let window = NSWindow(contentRect: rect.offsetBy(dx: -4000, dy: 0), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.contentView = view
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    try #require(view.layer === layer)

    let renderer = CanvasRenderer(view: view)
    renderer.overlapsPaint = scenario != .standard
    let info = ProcessInfo.processInfo
    let reduced = info.environment["CHROMA_CANVAS_REDUCED_QUALITY"].map { $0 == "1" }
        ?? (info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical)
    let overlap = renderer.overlapsPaint && !reduced
    layer.failThird.store(scenario == .acquireFailed, ordering: .relaxed)
    layer.device = renderer.compositor.context.device
    layer.pixelFormat = view.colorPixelFormat
    layer.drawableSize = view.drawableSize

    let doc = Document(size: IntSize(width: 128, height: 128), background: .white)
    renderer.viewport = .fit(doc.size, in: rect.size)
    renderer.document = doc
    var frames = 0
    // A covered test window can report zero presentation time. Check which input
    // was attached to each drawable here. The foreground probe checks display times.
    var inputs: [Double] = [], reported: [Double] = []
    renderer.onPresentationResult = { _, input, _ in
        if let input { reported.append(input) }
    }
    renderer.onFrameRendered = { frames += 1 }
    renderer.setWindowVisible(true)
    defer {
        renderer.setWindowVisible(false)
        for _ in 0..<3 { layer.allow() }
    }
    func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
    func wait(for ready: () -> Bool) async throws {
        // The rest of the render suite can monopolize the main actor during shader setup.
        let deadline = ContinuousClock.now + .seconds(frames == 0 ? 90 : 30)
        while !ready() && ContinuousClock.now < deadline {
            spin()
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(ready(), "frames \(frames), requests \(layer.requests), size \(layer.drawableSize), expected \(view.drawableSize)")
    }
    try await wait {
        renderer.draw(in: view)
        return frames > 0
    }
    let initial = frames
    layer.arm()
    func dab(_ x: Int) {
        // Offset the input clock to put all samples on a known side of the preparation
        // budget regardless of how long the test runner takes to unblock the layer.
        inputs.append(CACurrentMediaTime() + (scenario == .noElapsedTime ? 10 : -10))
        renderer.updateDocument(doc, dirty: IntRect(x: x, y: 0, width: 8, height: 8),
                                paintTimestamp: inputs.last)
    }
    dab(0)
    for index in 1...3 {
        try await wait { layer.requests == index }
        if index != 3 || scenario != .noFurtherInput { dab(index * 16) }
        if index == 3, scenario == .hide {
            renderer.setWindowVisible(false)
            layer.allow()
            renderer.setWindowVisible(true)
        } else {
            layer.allow()
        }
    }
    let combinesLast = (overlap && scenario != .noElapsedTime) || scenario == .hide || scenario == .noFurtherInput
    let count = combinesLast ? 3 : 4
    // Offscreen windows may have no display ticks to drive a retry.
    try await wait {
        if scenario == .acquireFailed || scenario == .hide { renderer.draw(in: view) }
        return frames >= initial + count || (scenario == .noElapsedTime && reported.last == inputs.last)
    }
    if scenario != .hide {
        let last = try #require(inputs.last)
        try await wait { reported.contains(last) }
        let expected = combinesLast ? [inputs[0], inputs[1], last] : inputs
        #expect(reported.sorted() == expected)
    }
    #expect(layer.requests == count + (scenario == .acquireFailed || scenario == .hide ? 1 : 0))
    #expect(frames == initial + count)
}
