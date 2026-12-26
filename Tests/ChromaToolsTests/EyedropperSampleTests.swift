import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

/// Sample All Layers reads the composite on a worker. The renderer here waits at a gate, so a test decides when a sample
/// arrives.
@MainActor @Suite struct EyedropperSampleTests {
    private final class Renderer: @unchecked Sendable {
        struct Failure: Error {}
        /// Guards the state below.
        private let state = NSCondition()
        private var isOpen = false
        private var reads: [Int] = []
        private var finished = 0
        let fails: Bool
        /// Reached only when something is broken. A blocked wait then fails its test and leaves no thread behind.
        private let limit = Date().addingTimeInterval(60)

        init(fails: Bool) { self.fails = fails }

        /// The color says where the sample was taken.
        static func color(_ x: Int) -> RGBA { RGBA(r: Float(x) / 256, g: 0.25, b: 0.5) }

        @Sendable func sample(_ rect: IntRect) throws -> RGBA? {
            let opened = state.withLock {
                reads.append(rect.minX)
                state.broadcast()
                let opened = wait { isOpen }
                finished += 1
                state.broadcast()
                return opened
            }
            if fails || !opened { throw Failure() }
            return Self.color(rect.minX)
        }

        /// The left edge of each square read, in order.
        var points: [Int] { state.withLock { reads } }
        func open() { state.withLock { isOpen = true; state.broadcast() } }
        func close() { state.withLock { isOpen = false } }
        func waitUntilReading(_ x: Int) -> Bool { state.withLock { wait { reads.last == x } } }
        func waitUntilIdle() -> Bool { state.withLock { wait { finished == reads.count } } }

        /// Call it with `state` locked. False when the time ran out.
        private func wait(until done: () -> Bool) -> Bool {
            while !done() { guard state.wait(until: limit) else { return done() } }
            return true
        }
    }

    private func setUp(fails: Bool = false) throws -> (MockToolContext, any Tool, Renderer) {
        let ctx = MockToolContext(width: 200, height: 8)
        let renderer = Renderer(fails: fails)
        ctx.supportsDeferredBrushCommit = true
        ctx.colorSampler = renderer.sample
        ctx.options.paint.eyedropperSampleAllLayers = true
        ctx.options.paint.eyedropperSampleSize = 1
        return (ctx, try #require(PaintTools.make(.eyedropper)), renderer)
    }

    private func at(_ x: Int, _ modifiers: ToolModifiers = []) -> ToolEvent { paintEvent(Double(x) + 0.5, 2.5, modifiers) }

    @Test func aDragSamplesOnTheWorkerAndEndsOnItsLastPoint() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        tool.mouseDown(at(10), ctx)
        for x in 11...60 { tool.mouseDragged(at(x), ctx) }
        #expect(ctx.compositeSamples == 0, "no sample is read inside an event")
        #expect(!tool.overlay(ctx).isEmpty)
        tool.mouseUp(at(61), ctx)
        #expect(ctx.compositeSamples == 0, "no sample is read inside an event")
        #expect(tool.hasPendingState && ctx.foregroundColor == .black)
        #expect(tool.overlay(ctx).isEmpty)

        renderer.open()
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(ctx.foregroundColor == Renderer.color(61))
        #expect(ctx.backgroundColor == .white)
        #expect(!tool.hasPendingState && ctx.actions.isEmpty)
        #expect(renderer.points.count <= 2 && renderer.points.last == 61, "points overtaken by newer ones are skipped")
    }

    @Test func aReleasedSampleArrivesWithoutMoreInput() async throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        click(tool, at(33), ctx)
        try #require(tool.hasPendingState)
        renderer.open()
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while tool.hasPendingState, ContinuousClock.now < deadline { await Task.yield() }
        #expect(ctx.foregroundColor == Renderer.color(33))
    }

    @Test func eachSwatchKeepsItsOwnLastSample() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        tool.mouseDown(at(10), ctx)
        tool.mouseDragged(at(20), ctx)
        tool.mouseDragged(at(20, .option), ctx)
        tool.mouseDragged(at(30, .option), ctx)
        tool.mouseUp(at(40, .option), ctx)
        renderer.open()
        tool.commitPending(ctx)
        #expect(ctx.foregroundColor == Renderer.color(20))
        #expect(ctx.backgroundColor == Renderer.color(40))
    }

    @Test func aRestingPointerIsSampledOnce() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        renderer.open()
        tool.mouseDown(at(10), ctx)
        for _ in 0..<5 { tool.mouseDragged(at(10), ctx) }
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(tool.hasPendingState && ctx.foregroundColor == Renderer.color(10), "the press goes on")
        tool.mouseDragged(at(10), ctx)
        tool.mouseUp(at(10), ctx)
        #expect(!tool.hasPendingState)
        #expect(renderer.points == [10])

        // Going back to a point samples it again.
        tool.mouseDown(at(10), ctx)
        for x in [70, 10] {
            tool.mouseDragged(at(x), ctx)
            tool.resolvePendingPaint(ctx, includeInProgress: false)
            #expect(ctx.foregroundColor == Renderer.color(x))
        }
        tool.mouseUp(at(10), ctx)
        #expect(ctx.foregroundColor == Renderer.color(10))
    }

    @Test(arguments: [false, true])
    func escapeDropsTheSampleOnItsWay(published: Bool) async throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        ctx.foregroundColor = paintRed
        ctx.backgroundColor = paintBlue
        tool.mouseDown(at(10), ctx)
        if published {
            renderer.open()
            tool.mouseDragged(at(12, .option), ctx)
            tool.resolvePendingPaint(ctx, includeInProgress: false)
            #expect(ctx.foregroundColor == Renderer.color(10) && ctx.backgroundColor == Renderer.color(12))
            renderer.close()
            tool.mouseDragged(at(14), ctx)
        }
        try #require(ctx.compositeSamples == 0, "the sample was read inside the event")
        try #require(renderer.waitUntilReading(published ? 14 : 10), "the worker never read the sample")
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(!tool.hasPendingState)
        #expect(ctx.foregroundColor == paintRed && ctx.backgroundColor == paintBlue)
        renderer.open()
        try #require(renderer.waitUntilIdle())
        for _ in 0..<20 { await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } } }
        tool.mouseUp(at(14), ctx)
        #expect(ctx.foregroundColor == paintRed && ctx.backgroundColor == paintBlue)
    }

    /// Releasing finishes the choice, as it does when the sample is already in.
    @Test func escapeAfterReleaseKeepsTheSample() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        click(tool, at(50), ctx)
        try #require(tool.hasPendingState)
        #expect(!tool.keyDown(.escape, modifiers: [], ctx))
        renderer.open()
        tool.cancelPending(ctx)
        #expect(ctx.foregroundColor == Renderer.color(50) && !tool.hasPendingState)
    }

    /// The new color can equal the swatch as it was, so comparing colors isn't enough.
    @Test(arguments: [paintBlue, RGBA.black])
    func aColorChosenAfterwardsStays(_ chosen: RGBA) throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        click(tool, at(50), ctx)
        try #require(tool.hasPendingState)
        ctx.foregroundColor = chosen
        renderer.open()
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(ctx.foregroundColor == chosen && !tool.hasPendingState)
    }

    @Test func choosingTheOtherSwatchLeavesTheSampleAlone() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        click(tool, at(50), ctx)
        try #require(tool.hasPendingState)
        ctx.backgroundColor = paintBlue
        renderer.open()
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(ctx.foregroundColor == Renderer.color(50) && ctx.backgroundColor == paintBlue)
    }

    @Test func aPressFinishesTheSampleBeforeIt() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        click(tool, at(50), ctx)
        try #require(tool.hasPendingState)
        renderer.open()
        tool.mouseDown(at(90), ctx)
        #expect(ctx.foregroundColor == Renderer.color(50))
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.foregroundColor == Renderer.color(50), "Escape goes back to the color at the press")
    }

    @Test func aFailedSampleSaysSoAndKeepsTheColor() throws {
        let (ctx, tool, renderer) = try setUp(fails: true)
        defer { renderer.open() }
        click(tool, at(50), ctx)
        try #require(tool.hasPendingState)
        renderer.open()
        tool.commitPending(ctx)
        #expect(ctx.messages.count == 1 && ctx.messages.first?.contains("sample") == true)
        #expect(ctx.foregroundColor == .black && !tool.hasPendingState)
    }

    /// One layer is read directly, so its color is there at once.
    @Test func samplingOneLayerStaysInTheEvent() throws {
        let (ctx, tool, renderer) = try setUp()
        defer { renderer.open() }
        ctx.options.paint.eyedropperSampleAllLayers = false
        let id = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(id) { $0.withPixels { $0.surface.fill(premultiplied: paintBlue.premultiplied, in: IntRect(x: 0, y: 0, width: 200, height: 8)) } }
        tool.mouseDown(at(50), ctx)
        #expect(ctx.foregroundColor == paintBlue)
        tool.mouseUp(at(50), ctx)
        #expect(!tool.hasPendingState && renderer.points.isEmpty)
    }
}
