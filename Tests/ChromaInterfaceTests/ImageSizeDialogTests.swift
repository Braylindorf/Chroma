import AppKit
import ChromaCore
@testable import ChromaUI
import SwiftUI
import Testing

/// The size rules that Image Size, Canvas Size and New Document share.
@MainActor @Suite struct ImageSizeDialogTests {
    /// The sizes after each number a Resolution field applies while one is typed into it.
    private func typing(_ resolutions: [Double], over old: Double, _ width: Double, _ height: Double,
                        fit: (Double) -> Double) -> (Double, Double) {
        var scaling = ResolutionScaling(), size = (width, height), current = old
        for new in resolutions {
            size = scaling.size(size.0, size.1, from: current, to: new, unit: .inches, fit: fit)
            current = new
        }
        return size
    }

    @Test func resolutionsTypedOnTheWayCostNoPixels() {
        let whole: (Double) -> Double = { max(1, $0.rounded()) }
        #expect(typing([3, 30, 300], over: 72, 1000, 667, fit: whole) == (4167, 2779))
        #expect(typing([3, 30, 300], over: 72, 20, 20, fit: whole) == (83, 83))
        // Half an inch at 300 ppi in New Document, which keeps fractions but no side under a pixel.
        let half = typing([1, 15, 150], over: 300, 150, 150) { clamp($0, 1, maxDocumentSide) }
        #expect(half == (75, 75))
    }

    /// A size set between two resolution edits is the one that scales from then on.
    @Test func aSizeSetInBetweenIsTheNewStart() {
        var scaling = ResolutionScaling()
        let whole: (Double) -> Double = { max(1, $0.rounded()) }
        #expect(scaling.size(1000, 500, from: 100, to: 10, unit: .inches, fit: whole) == (100, 50))
        #expect(scaling.size(40, 20, from: 10, to: 100, unit: .inches, fit: whole) == (400, 200))
        #expect(scaling.size(400, 200, from: 100, to: 300, unit: .pixels, fit: whole) == (400, 200))
        #expect(scaling.size(400, 200, from: 300, to: 150, unit: .inches, fit: whole) == (200, 100))
    }

    @Test func aSizeHasToFitTheSideLimitAndTheMemory() throws {
        let memory: UInt64 = 64 << 30
        func reason(_ w: Int, _ h: Int, from current: IntSize = .init(width: 100, height: 100)) -> String? {
            DocumentSizeLimit.reason(.init(width: w, height: h), bytesPerPixel: 4, from: current, memory: memory)
        }
        #expect(reason(4000, 3000) == nil)
        #expect(reason(300_000, 1) == nil)
        #expect(try #require(reason(300_001, 1)).contains("300,000") || Locale.current.groupingSeparator != ",")
        #expect(try #require(reason(300_000, 300_000)).contains("memory"))
        #expect(reason(Int.max, Int.max) != nil)
        #expect(reason(0, 10) != nil)
        // 131,072 × 131,072 RGBA8 is exactly 64 GB.
        #expect(reason(131_072, 131_072) == nil)
        #expect(reason(131_073, 131_072) != nil)
        // A document over the limits can still get smaller or turn on its side.
        let large = IntSize(width: 290_000, height: 280_000)
        #expect(reason(280_000, 290_000, from: large) == nil)
        #expect(reason(200_000, 200_000, from: large) == nil)
        #expect(reason(290_001, 280_000, from: large) != nil)
    }

    /// Image Size shows the size it refuses. 300,000 pixels at 1 ppi, in inches, become 3 billion at 10,000 ppi.
    @Test func aRefusedSizeCanBeShown() {
        #expect(memory(4000, 3000, format: .rgba8) == ByteCountFormatter.string(fromByteCount: 48_000_000, countStyle: .memory))
        #expect(!memory(3_000_000_000, 3_000_000_000, format: .rgba8).isEmpty)
        #expect(!memory(Int.max, Int.max, format: .rgba32f).isEmpty)
        // The same change again and again, with the resolution put back in pixels each time.
        var scaling = ResolutionScaling(), side = 1000.0
        for _ in 0..<8 {
            side = scaling.size(side, side, from: 1, to: 10_000, unit: .inches) { max(1, $0.rounded()) }.0
            side = scaling.size(side, side, from: 10_000, to: 1, unit: .pixels) { max(1, $0.rounded()) }.0
        }
        #expect(Int(exactly: side) != nil && side > maxDocumentSide)
    }

    @Test func canvasSizeCanShrinkAnOversizedSideAndFillOnlyTheNewRows() throws {
        let original = IntSize(width: 300_004, height: 2)
        let document = Document(size: original, background: nil)
        let session = EditorSession(document: document, name: "Wide", app: AppModel())
        let target = IntSize(width: 300_002, height: 4)
        session.resizeCanvas(to: target, anchor: .center, interfaceFill: .white)
        #expect(session.document.size == target)
        #expect(session.history.entries.map(\.name) == ["Open", "Canvas Size"])
        let fill = try #require(session.document.layers.first?.raster)
        #expect((0...3).map { fill.pixel(atDocument: IntPoint(x: 100, y: $0)).w } == [1, 0, 0, 1])
        session.undo()
        #expect(session.document.size == original)
        #expect(session.document.layers.count == 1)
    }

    /// The commands refuse what the dialogs don't offer.
    @Test func resizingPastTheLimitChangesNothingAndSaysWhy() {
        let app = AppModel()
        let session = EditorSession(document: Document(size: .init(width: 8, height: 8), background: .white), name: "Small", app: app)
        app.activeSession = session
        let tooLarge = IntSize(width: 300_001, height: 8)
        let edits: [() -> Void] = [
            { session.resizeImage(to: tooLarge, interpolation: .bilinear, resolution: 72) },
            { session.resizeCanvas(to: tooLarge, anchor: .center, interfaceFill: .white) },
            { session.resizeCanvas(to: tooLarge, anchor: .center, swatch: .background) },
            { app.createDocument(NewDocumentSpec(name: "Wide", size: tooLarge)) },
            { app.createDocument(NewDocumentSpec(name: "Wide", size: tooLarge, colorMode: .cmyk)) },
        ]
        for edit in edits {
            session.statusMessage = nil
            edit()
            #expect(session.statusMessage?.contains("pixels each way") == true)
            #expect(session.document.size == .init(width: 8, height: 8))
            #expect(session.history.entries.count == 1)
            #expect(app.sessions.isEmpty)
        }
    }
}
