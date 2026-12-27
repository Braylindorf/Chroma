import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// Start at desktop and compact sizes (Home, Templates, Recent and projects) and File ▸ New (a US print
/// template in inches; a saved CMYK template in picas with a custom background), light and dark, to PNGs.
/// Uses a temporary project store and demo files; opt-in:
/// `CHROMA_START_SNAPSHOTS=<dir> swift test --filter StartSnapshots`.
@MainActor
@Suite(.serialized) struct StartSnapshots {
    @Test func startWindowAndNewDocument() async throws {
        guard let out = ProcessInfo.processInfo.environment["CHROMA_START_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-start-snap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // Demo documents and a store of their own.
        let colors: [(String, RGBA, RGBA)] = [
            ("Hero Banner", RGBA(r: 0.95, g: 0.55, b: 0.2, a: 1), RGBA(r: 0.6, g: 0.1, b: 0.4, a: 1)),
            ("Product Shot", RGBA(r: 0.2, g: 0.5, b: 0.9, a: 1), RGBA(r: 0.1, g: 0.8, b: 0.7, a: 1)),
            ("Poster Draft", RGBA(r: 0.9, g: 0.85, b: 0.3, a: 1), RGBA(r: 0.2, g: 0.6, b: 0.3, a: 1)),
            ("Logo Sketch", RGBA(r: 0.85, g: 0.85, b: 0.9, a: 1), RGBA(r: 0.3, g: 0.3, b: 0.4, a: 1)),
        ]
        let urls = try colors.map { try Self.writePNG(work.appendingPathComponent("\($0.0).png"), $0.1, $0.2) }
        let library = ProjectLibrary(storeURL: work.appendingPathComponent("Projects.json"))
        let previous = ProjectLibrary.shared
        defer { ProjectLibrary.shared = previous }
        ProjectLibrary.shared = library
        let campaign = library.createProject(named: "Spring Campaign")
        library.createProject(named: "Brand Refresh")
        library.createProject(named: "Client — Northwind")
        let root = ProjectLocation(projectID: campaign.id, folderID: nil)
        let drafts = try #require(library.createFolder(named: "Drafts", in: root))
        library.createFolder(named: "Final", in: root)
        library.createFolder(named: "Round 1", in: ProjectLocation(projectID: campaign.id, folderID: drafts.id))
        library.add(Array(urls.prefix(3)), to: root)
        library.add([work.appendingPathComponent("Old Moodboard.psd")], to: root)   // never existed: missing

        let defaults = TestDefaults.make("start-snapshots")
        let app = AppModel()
        let desktop = CGSize(width: 1440, height: 900)
        let compact = CGSize(width: 940, height: 640)
        func start(_ page: StartSelection, _ name: String, size: CGSize, list: Bool = false) async throws {
            defaults.set(page.stored, forKey: "chroma.start.selection")
            defaults.set(list ? "list" : "grid", forKey: "chroma.start.recentsLayout")
            let view = StartView(recents: RecentDocuments(defaults: defaults)).environment(app).defaultAppStorage(defaults)
            try await render(view, size: size, name: name, in: outDir)
        }
        defaults.set(urls.map(\.path), forKey: "chroma.recentDocuments")
        try await start(.home, "start-home", size: desktop)
        try await start(.home, "start-compact", size: NewDocumentDialog.minSize)
        try await start(.templates, "start-templates", size: desktop)
        try await start(.recent, "start-recent", size: compact, list: true)
        try await start(.project(campaign.id), "start-project", size: desktop)
        try await start(.project(campaign.id), "start-project-list", size: compact, list: true)
        defaults.removeObject(forKey: "chroma.recentDocuments")
        ProjectLibrary.shared = ProjectLibrary(storeURL: work.appendingPathComponent("Empty.json"))
        try await start(.home, "start-empty", size: desktop)

        // File ▸ New: Letter from Print.
        defaults.set("print", forKey: "chroma.newDocument.category")
        let letter = try #require(TemplateCategory.print.builtIns.first)
        try await render(NewDocumentDialog(startingTemplate: letter).environment(app).defaultAppStorage(defaults), size: NewDocumentDialog.size,
                   name: "new-letter", in: outDir)
        // A saved-style template: CMYK 16-bit, picas, px/cm, custom background, anamorphic pixels.
        var custom = DocumentTemplate.physical("Magazine Spread", 102, 66, .picas, ppi: 300)
        custom.resolutionUnit = .pixelsPerCentimeter
        custom.colorMode = .cmyk; custom.bitDepth = .sixteen
        custom.background = .custom; custom.customBackground = RGBA(r: 0.98, g: 0.93, b: 0.84, a: 1)
        custom.pixelAspectRatio = PixelAspectRatio.presets[6]
        try await render(NewDocumentDialog(startingTemplate: custom, startingTemplateIsSaved: true).environment(app).defaultAppStorage(defaults),
                   size: NewDocumentDialog.size, name: "new-cmyk-picas", in: outDir)
        // Web's first template at the smallest size, and a tall transparent canvas.
        defaults.set("web", forKey: "chroma.newDocument.category")
        let web = try #require(TemplateCategory.web.builtIns.first)
        try await render(NewDocumentDialog(startingTemplate: web, available: NewDocumentDialog.minSize).environment(app).defaultAppStorage(defaults),
                         size: NewDocumentDialog.minSize, name: "new-compact", in: outDir)
        defaults.set("social", forKey: "chroma.newDocument.category")
        var story = try #require(TemplateCategory.social.builtIns.first { $0.name == "Story / Reel" })
        story.background = .transparent
        try await render(NewDocumentDialog(startingTemplate: story, startingTemplateIsSaved: true).environment(app).defaultAppStorage(defaults),
                         size: NewDocumentDialog.size, name: "new-story", in: outDir)
    }

    private func render<V: View>(_ view: V, size: CGSize, name: String, in dir: URL) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: size.width, height: size.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .seconds(1))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }

    private static func writePNG(_ url: URL, _ a: RGBA, _ b: RGBA) throws -> URL {
        let w = 480, h = 320
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        let cg = { (c: RGBA) in CGColor(srgbRed: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1) }
        let gradient = CGGradient(colorsSpace: nil, colors: [cg(a), cg(b)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: w, y: h), options: [])
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 170, y: 90, width: 140, height: 140))
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }
}
