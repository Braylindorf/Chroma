import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Rulers in every unit, grid geometry and its overlay layer, guide clipping, and the persisted preferences behind
/// the Properties panel's Rulers & Grids and Guides sections.
@MainActor
@Suite struct CanvasViewAidsTests {
    // MARK: Ruler ticks

    @Test(arguments: LengthUnit.allCases) func rulerTicksInEveryUnit(_ unit: LengthUnit) throws {
        for resolution in [72.0, 300] {
            for zoom in [0.05, 0.25, 1, 4, 32] {
                let reference = 1200.0
                let (layout, ticks) = RulerScale.ticks(from: -100, to: 1300, pointsPerPixel: zoom, unit: unit,
                                                       resolution: resolution, reference: reference)
                let pxPerUnit = RulerScale.pixelsPerUnit(unit, resolution: resolution, reference: reference)
                let labelPoints = layout.step * pxPerUnit * zoom
                #expect(labelPoints >= 50, "\(unit) @\(zoom)×/\(resolution) ppi: labels \(labelPoints) pt apart")
                #expect(labelPoints < 50 * 2.6 || layout.step == RulerScale.niceSteps.first, "the smallest step that fits")
                let minorPoints = labelPoints / Double(layout.divisions)
                #expect(layout.divisions == 1 || minorPoints >= 5, "minor ticks \(minorPoints) pt apart")
                if unit == .pixels { #expect(layout.step / Double(layout.divisions) >= 1, "no ticks between pixels") }
                let majors = ticks.filter(\.isMajor)
                #expect(!majors.isEmpty)
                #expect(zip(ticks, ticks.dropFirst()).allSatisfy { $0.position < $1.position })
                for m in majors {
                    let label = try #require(m.label)
                    let value = try #require(Double(label))
                    #expect(abs(value * pxPerUnit - m.position) < 1e-6 * max(1, abs(m.position)), "label \(label) sits at its value")
                }
                #expect(ticks.first!.position <= -100 && ticks.last!.position >= 1300, "ticks cover the range")
            }
        }
    }

    @Test func rulerLabelsReadNaturally() {
        // 72 ppi, 1:1: inches every inch with tenths; centimeters every 2 cm; points every 50; picas every 5.
        func layout(_ u: LengthUnit) -> RulerScale.Layout {
            RulerScale.layout(pointsPerPixel: 1, unit: u, resolution: 72, reference: 1000)
        }
        #expect(layout(.pixels) == .init(step: 50, divisions: 5, decimals: 0))
        #expect(layout(.inches) == .init(step: 1, divisions: 10, decimals: 0))
        #expect(layout(.centimeters).step == 2)
        #expect(layout(.millimeters).step == 20)
        #expect(layout(.points).step == 50)
        #expect(layout(.picas).step == 5)
        #expect(layout(.percent).step == 5, "10 px per percent at 1000 px")
        // Zoomed far into inches: fractional labels.
        let fine = RulerScale.ticks(from: 0, to: 72, pointsPerPixel: 16, unit: .inches, resolution: 72, reference: 1)
        #expect(fine.layout.step == 0.05)
        #expect(fine.ticks.compactMap(\.label).prefix(3) == ["0", "0.05", "0.1"])
    }

    // MARK: Grid

    @Test func gridSpacingInUnits() {
        var g = GridSettings()
        g.spacing = 1; g.spacingUnit = .inches
        #expect(GridGeometry.spacing(g, resolution: 300, documentSize: IntSize(width: 10, height: 10)) == (300, 300))
        g.spacing = 10; g.spacingUnit = .percent
        let s = GridGeometry.spacing(g, resolution: 72, documentSize: IntSize(width: 800, height: 600))
        #expect(s.x == 80 && s.y == 60)
        g.spacing = 2; g.spacingUnit = .centimeters
        #expect(abs(GridGeometry.spacing(g, resolution: 254, documentSize: .zero).x - 200) < 1e-9)
    }

    @Test func gridLevelOfDetail() {
        let all = 0.0...1000
        let full = GridGeometry.lines(length: 1000, spacing: 100, subdivisions: 4, visible: all, zoom: 1)
        #expect(full.major == stride(from: 0.0, through: 1000, by: 100).map { $0 })
        #expect(full.minor.count == 30)
        let far = GridGeometry.lines(length: 1000, spacing: 100, subdivisions: 4, visible: all, zoom: 0.05)
        #expect(far.major.count == 11 && far.minor.isEmpty, "subdivisions drop out below 4 pt apart")
        #expect(GridGeometry.lines(length: 1000, spacing: 100, subdivisions: 4, visible: all, zoom: 0.03) == ([], []))
        let part = GridGeometry.lines(length: 1000, spacing: 100, subdivisions: 1, visible: 250...520, zoom: 1)
        #expect(part.major == [300, 400, 500], "only the visible lines")
    }

    @Test func gridOverlayRebuildsOnlyWhenItsInputChanges() {
        let v = GridOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var input = GridOverlayView.Input(transform: .identity, documentSize: IntSize(width: 400, height: 300),
                                          viewSize: CGSize(width: 400, height: 300), zoom: 1, resolution: 72, settings: GridSettings())
        v.update(input)
        #expect(!v.isHidden)
        #expect(v.rebuilds == 1)
        #expect(v.lineCounts.major == 5 + 4 && v.lineCounts.minor == 12 + 9)
        v.update(input)
        #expect(v.rebuilds == 1, "same view, same grid: no work")
        input.transform = CGAffineTransform(translationX: 10, y: 0)
        v.update(input)
        #expect(v.rebuilds == 2)
        v.update(nil)
        #expect(v.isHidden)
    }

    @Test func guidesAreClippedToTheView() throws {
        let r = CGRect(x: 0, y: 0, width: 100, height: 50)
        let (a, b) = try #require(CanvasOverlayView.clip(CGPoint(x: -1e6, y: 20), CGPoint(x: 1e6, y: 20), to: r))
        #expect(a == CGPoint(x: 0, y: 20) && b == CGPoint(x: 100, y: 20))
        #expect(CanvasOverlayView.clip(CGPoint(x: -1e6, y: 80), CGPoint(x: 1e6, y: 80), to: r) == nil)
    }

    // MARK: Preferences

    @Test func lockedGuidesRejectAddingAtTheMutation() {
        let s = EditorSession(document: Document(size: IntSize(width: 8, height: 8)), name: "Guide", app: AppModel())
        s.guidesLocked = true
        let history = s.history.currentIndex
        s.addGuide(.vertical, at: 3.5)
        #expect(s.document.guides.isEmpty)
        #expect(s.history.currentIndex == history)
    }

    @Test func preferencesPersist() {
        let d = TestDefaults.make("canvasPrefs")
        let p = CanvasPreferences(defaults: d)
        #expect(p.rulerUnit == .pixels && p.guides.style == .solid && p.canvasAspectLocked)
        p.rulerUnit = .picas
        p.resolutionUnit = .pixelsPerCentimeter
        p.guides.style = .dotted
        p.grid.subdivisions = 8
        p.grid.spacingUnit = .millimeters
        p.canvasAspectLocked = false
        let q = CanvasPreferences(defaults: d)
        #expect(q.rulerUnit == .picas)
        #expect(q.resolutionUnit == .pixelsPerCentimeter)
        #expect(q.guides.style == .dotted)
        #expect(q.grid.subdivisions == 8 && q.grid.spacingUnit == .millimeters)
        #expect(!q.canvasAspectLocked)
    }

    @Test func menuStateTracksGrid() {
        let app = AppModel()
        let s = EditorSession(document: Document(size: IntSize(width: 8, height: 8)), name: "Grid", app: app)
        app.activeSession = s
        let grid = s.showGrid
        defer { s.showGrid = grid }   // persists app-wide
        s.showGrid = false
        let before = MenuState(app)
        s.showGrid = true
        #expect(MenuState(app) != before && MenuState(app).grid)
    }
}
