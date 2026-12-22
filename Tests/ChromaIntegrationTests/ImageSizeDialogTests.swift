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
}
