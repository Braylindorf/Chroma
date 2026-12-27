import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

@MainActor
@Suite(.serialized) struct StartWindowTests {

    @Test func homeSearchAndTemplateCreation() throws {
        #expect(StartBanner.artwork != nil)
        let defaults = TestDefaults.make("home")
        defaults.set(["/Studio/Poster.png", "/Web/Banner.psd"], forKey: "chroma.recentDocuments")
        let app = AppModel()
        let view = StartView(recents: RecentDocuments(defaults: defaults)).environment(app).defaultAppStorage(defaults)
        let panel = HostedPanel(view, size: CGSize(width: 1200, height: 820), hasKeyboard: true)
        defer { panel.close() }
        app.openWindow = nil
        #expect(panel.button("New Document…") != nil && panel.button("Open…") != nil)
        #expect(panel.type("banner", into: "Search recent files"))
        #expect(panel.button("Open Banner.psd") != nil && panel.button("Open Poster.png") == nil)
        #expect(panel.type("nothing", into: "Search recent files"))
        #expect(panel.shows("No matches for “nothing”"))
        #expect(panel.press("Clear search"))
        #expect(panel.button("Open Poster.png") != nil)
        #expect(panel.press("Show as list"))
        #expect(defaults.string(forKey: "chroma.start.recentsLayout") == "list")
        panel.click("All templates", count: 1)
        try #require(panel.wait { panel.field("Search templates") != nil })
        #expect(panel.type("Square Post", into: "Search templates"))
        let tile = try #require(panel.elements.first { $0.label.hasPrefix("New Document from Square Post") })
        panel.click(tile.label, count: 1)
        try #require(panel.wait { panel.window.attachedSheet != nil })
        let sheet = HostedPanel(reading: try #require(panel.window.attachedSheet))
        #expect(app.sessions.isEmpty)
        #expect(sheet.wait { sheet.button("Create")?.isEnabled == true })
        #expect(sheet.press("Create"))
        let document = try #require(app.sessions.first?.document)
        #expect(document.size == IntSize(width: 1080, height: 1080))
    }

    @Test func selectionRestoresProjectsAndTheOriginalLandingPage() {
        let id = UUID()
        #expect(StartSelection(stored: id.uuidString) == .project(id))
        #expect(StartSelection(stored: "recent") == .home)
        #expect(StartSelection(stored: "unknown") == .home)
        for item in [StartSelection.home, .templates, .recent, .project(id)] {
            #expect(StartSelection(stored: item.stored) == item)
        }
    }

    @Test func searchAndSortLeaveTheRecentListInOpeningOrder() {
        let files = ["/Print/Café 10.psd", "/Web/Logo.chroma", "/Print/Café 2.png"].map { URL(fileURLWithPath: $0) }
        #expect(RecentOrder.opened.results(files, matching: "  ") == files)
        #expect(RecentOrder.opened.results(files, matching: " CAFE ") == [files[0], files[2]])
        #expect(RecentOrder.name.results(files, matching: "print") == [files[2], files[0]])
        #expect(RecentOrder.kind.results(files, matching: "") == [files[1], files[2], files[0]])
        #expect(RecentOrder.name.results(files, matching: ".psd") == [files[0]])
        #expect(RecentOrder.opened.results(files, matching: "none").isEmpty)
        #expect(RecentOrder.opened.results(files, matching: "") == files)
    }

    @Test func quickStartUsesTheCatalogAndFullSavedTemplates() throws {
        let builtIns = StartTemplate.quickStart(saved: [])
        #expect(builtIns.count >= 5)
        #expect(Set(builtIns.map(\.id)).count == builtIns.count)
        for item in builtIns {
            #expect(item.category.builtIns.contains(item.template))
            #expect(!item.isSaved)
        }
        var custom = DocumentTemplate.physical("Cover", 8, 10, .inches, ppi: 300)
        custom.colorMode = .cmyk
        custom.bitDepth = .sixteen
        custom.background = .transparent
        let first = try #require(StartTemplate.quickStart(saved: [custom]).first)
        #expect(first.isSaved && first.template == custom)
        #expect(first.matches("cover") && first.matches("2400") && first.matches("8 × 10"))
        #expect(!first.matches("story"))
    }
}
