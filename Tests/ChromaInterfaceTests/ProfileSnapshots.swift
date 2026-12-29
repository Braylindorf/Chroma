import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import PrismColorCore
import SwiftUI
import Testing

/// The profile lists (RGB at 32 bits, CMYK, Grayscale), Assign and Convert to Profile, Color
/// Settings and New Document in Grayscale, light and dark, to PNGs. Uses its own settings and no installed files;
/// opt-in: `CHROMA_PROFILE_SNAPSHOTS=<dir> swift test --filter ProfileSnapshots`.
@MainActor
@Suite(.serialized) struct ProfileSnapshots {
    @Test func profileScreens() async throws {
        guard let out = ProcessInfo.processInfo.environment["CHROMA_PROFILE_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let library = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("snap")), files: [])
        await library.ready()
        let app = AppModel()
        app.profileLibrary = library

        func list(_ models: [ProfileColorModel], _ action: ProfileAction, _ subject: ProfileSubject, _ selection: String?) -> some View {
            ProfileListView(library: library, models: models, action: action, subject: subject, selection: selection,
                            choose: { _ in }, locate: { _, _ in }, loadFile: {})
        }
        try render(list([.rgb], .create(.rgb, .thirtyTwo), ProfileSubject(mode: .rgb, depth: .thirtyTwo), "rgb.srgb.linear"),
                   size: ProfileListView.size, name: "list-rgb-32", in: dir)
        try render(list([.cmyk], .create(.cmyk, .sixteen), ProfileSubject(mode: .cmyk, depth: .sixteen), "included.fogra39"),
                   size: ProfileListView.size, name: "list-cmyk", in: dir)
        try render(list([.gray], .create(.grayscale, .eight), ProfileSubject(mode: .grayscale, depth: .eight), "system.gray-22"),
                   size: ProfileListView.size, name: "list-gray", in: dir)

        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 640, height: 480), background: .white))
        defer { app.close(session) }
        session.document.colorProfile = .system(.sRGB, origin: .assumed)
        session.commit("Snapshot")
        try render(ProfileDialog(convert: true).environment(session).environment(app), size: CGSize(width: 480, height: 420),
                   name: "convert-rgb", in: dir)
        try render(ProfileDialog(convert: false).environment(session).environment(app), size: CGSize(width: 480, height: 260),
                   name: "assign-rgb", in: dir)
        try render(list([.rgb, .gray, .cmyk], .convert, ProfileSubject(session.document), "rgb.srgb"),
                   size: ProfileListView.size, name: "list-convert-from-rgb", in: dir)
        try render(ColorSettingsView(library: library, onDone: {}), size: CGSize(width: 480, height: 470), name: "color-settings", in: dir)

        let gray = DocumentTemplate(name: "Gray", width: 1200, height: 800, resolution: 300, colorMode: .grayscale, bitDepth: .sixteen)
        try render(NewDocumentDialog(startingTemplate: gray, startingTemplateIsSaved: true).environment(app),
                   size: NewDocumentDialog.size, name: "new-gray", in: dir)
    }

    private func render<V: View>(_ view: V, size: CGSize, name: String, in dir: URL) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: size.width, height: size.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            drain(1.0)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }

    private func drain(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
    }
}
