import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

/// The store behind Settings ▸ General, and what its changes reach.
@MainActor struct GeneralPreferencesTests {
    private typealias Key = GeneralPreferences.Key

    @Test func tiffCompressionFallsBackAndPersists() {
        let defaults = TestDefaults.make("tiff-compression")
        let preferences = GeneralPreferences(defaults: defaults)
        #expect(preferences.tiffCompression == .lzw)
        preferences.tiffCompression = .zip
        #expect(GeneralPreferences(defaults: defaults).tiffCompression == .zip)
        defaults.set("unknown", forKey: Key.tiffCompression)
        #expect(GeneralPreferences(defaults: defaults).tiffCompression == .lzw)
    }

    @Test func aNewMacStartsWithTheDefaults() {
        for prefs in [GeneralPreferences(), GeneralPreferences(defaults: TestDefaults.make("general"))] {
            #expect(prefs.opensDocumentsAsTabs && prefs.fillsScreen)
            #expect(prefs.appearance == .system && !prefs.isAppearanceForced && prefs.historyLimit == 60)
        }
    }

    @Test func everyChoiceSurvivesARelaunch() {
        let defaults = TestDefaults.make("general")
        let prefs = GeneralPreferences(defaults: defaults)
        prefs.opensDocumentsAsTabs = false
        prefs.fillsScreen = false
        prefs.setHistoryLimit(125)
        for choice in AppearanceChoice.allCases.reversed() {
            prefs.setAppearance(choice)
            let again = GeneralPreferences(defaults: defaults)
            #expect(again.appearance == choice && again.historyLimit == 125)
            #expect(!again.opensDocumentsAsTabs && !again.fillsScreen)
        }
        prefs.opensDocumentsAsTabs = true
        #expect(GeneralPreferences(defaults: defaults).opensDocumentsAsTabs)
    }

    /// These keys could be set from Terminal before there was a window for them. They are permanent.
    @Test func valuesSetFromTerminalAreRead() {
        let defaults = TestDefaults.make("general")
        defaults.set(false, forKey: "chroma.openDocumentsAsTabs")
        defaults.set(false, forKey: "chroma.openDocumentsFillScreen")
        defaults.set("Dark", forKey: "ChromaAppearance")
        let prefs = GeneralPreferences(defaults: defaults)
        #expect(!prefs.opensDocumentsAsTabs && !prefs.fillsScreen && prefs.appearance == .dark && !prefs.isAppearanceForced)
    }

    @Test func unreadableValuesGiveTheDefaults() {
        let defaults = TestDefaults.make("general")
        for key in [Key.documentsAsTabs, Key.fillScreen, Key.appearance, Key.historyLimit] {
            for value in ["purple" as Any, Data([1, 2]), [1, 2], 0.5, Double.infinity] {
                defaults.set(value, forKey: key)
                let prefs = GeneralPreferences(defaults: defaults)
                #expect(prefs.opensDocumentsAsTabs && prefs.fillsScreen && prefs.appearance == .system && prefs.historyLimit == 60, "\(key) = \(value)")
            }
            defaults.removeObject(forKey: key)
        }
    }

    @Test(arguments: [(-5, 10), (0, 10), (9, 10), (10, 10), (500, 500), (501, 500), (Int.max, 500)])
    func historyLimitsStayInRange(_ given: Int, _ expected: Int) {
        let defaults = TestDefaults.make("general")
        defaults.set(given, forKey: Key.historyLimit)
        #expect(GeneralPreferences(defaults: defaults).historyLimit == expected)
        let prefs = GeneralPreferences(defaults: TestDefaults.make("general"))
        prefs.setHistoryLimit(given)
        #expect(prefs.historyLimit == expected)
    }

    // MARK: Appearance

    @Test func theStartingAppearanceWinsOverTheSavedChoice() {
        func prefs(variable: String?, argument: String?, saved: String?) -> GeneralPreferences {
            let defaults = TestDefaults.make("appearance")
            if let saved { defaults.set(saved, forKey: Key.appearance) }
            return GeneralPreferences(defaults: defaults, environment: variable.map { ["CHROMA_APPEARANCE": $0] } ?? [:],
                                      launchArguments: argument.map { ["ChromaAppearance": $0] } ?? [:])
        }
        let cases: [(String?, String?, String?, AppearanceChoice, Bool)] = [
            (nil, nil, nil, .system, false), (nil, nil, "dark", .dark, false), (nil, nil, "light", .light, false),
            (nil, "light", "dark", .light, true), ("light", nil, "dark", .light, true), ("DARK", "light", "light", .dark, true),
            ("light", "dark", nil, .light, true), ("purple", nil, "dark", .dark, false), ("purple", "light", "dark", .light, true),
        ]
        for (variable, argument, saved, expected, forced) in cases {
            let p = prefs(variable: variable, argument: argument, saved: saved)
            #expect(p.appearance == expected && p.isAppearanceForced == forced, "\(variable ?? "–") \(argument ?? "–") \(saved ?? "–")")
            #expect((p.appearanceReason != nil) == forced)
        }
    }

    /// The delegate at launch, with the variable and the argument where macOS puts them. In a child process: both are
    /// the whole process's, and so is the app's appearance.
    @Test func theAppStartsInTheAppearanceItWasGiven() async {
        await #expect(processExitsWith: .success) {
            await MainActor.run {
                let app = NSApplication.shared, defaults = UserDefaults.standard
                var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                arguments["ChromaAppearance"] = "dark"
                defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
                ChromaAppDelegate().applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
                #expect(app.appearance?.name == .darkAqua)
                setenv("CHROMA_APPEARANCE", "light", 1)
                ChromaAppDelegate().applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
                #expect(app.appearance?.name == .aqua)
                AppModel.shared.preferences.setAppearance(.dark)
                #expect(app.appearance?.name == .aqua)
            }
        }
    }

    @Test func aForcedAppearanceCannotBeChangedOrSaved() {
        let defaults = TestDefaults.make("appearance")
        defaults.set("light", forKey: Key.appearance)
        let prefs = GeneralPreferences(defaults: defaults, environment: ["CHROMA_APPEARANCE": "dark"])
        var told = 0
        prefs.onAppearanceChange = { _ in told += 1 }
        prefs.setAppearance(.system)
        #expect(prefs.appearance == .dark && told == 0)
        #expect(GeneralPreferences(defaults: defaults).appearance == .light, "the saved choice is back at the next start")
    }

    @Test func theDelegateGivesTheAppEachAppearance() {
        // Stands in for the app, which would change every other test's windows.
        let target = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        target.isReleasedWhenClosed = false
        let defaults = TestDefaults.make("appearance"), app = AppModel()
        defaults.set("dark", forKey: Key.appearance)
        ChromaAppDelegate.install(GeneralPreferences(defaults: defaults), in: app, appearanceOf: target)
        #expect(target.appearance?.name == .darkAqua)
        app.preferences.setAppearance(.light)
        #expect(target.appearance?.name == .aqua)
        app.preferences.setAppearance(.system)
        #expect(target.appearance == nil)
        ChromaAppDelegate.install(GeneralPreferences(defaults: defaults, environment: ["CHROMA_APPEARANCE": "light"]), in: app, appearanceOf: target)
        app.preferences.setAppearance(.dark)
        #expect(target.appearance?.name == .aqua)
    }

    // MARK: History

    private func app() -> AppModel {
        let app = AppModel()
        app.openWindow = nil
        return app
    }
    private func document(_ app: AppModel, _ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, edits: Int) throws -> EditorSession {
        let spec = NewDocumentSpec(name: "History", size: IntSize(width: 8, height: 8), colorMode: mode, bitDepth: depth)
        let s = mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
        for i in stride(from: 1, through: edits, by: 1) { s.perform("Edit \(i)") { $0.layers[0].name = "\(i)" } }
        return s
    }

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.lab, .sixteen), (.cmyk, .eight)])
    func aNewLimitReachesOpenDocumentsAndNewOnes(_ mode: ColorMode, _ depth: BitDepth) throws {
        let app = app()
        let front = try document(app, mode, depth, edits: 30), back = try document(app, mode, depth, edits: 30)
        for _ in 0..<25 { back.undo() }
        let before = (front.document, front.structureRevision, front.pixelRevision, front.documentRevision)
        app.preferences.setHistoryLimit(12)
        #expect(front.history.entries.count == 12 && front.history.current.name == "Edit 30")
        #expect(front.document.layers[0].name == "30")
        #expect(before.1 == front.structureRevision && before.2 == front.pixelRevision && before.3 == front.documentRevision,
                "a limit change is not an edit")
        #expect(back.history.current.name == "Edit 5" && back.history.entries.last?.name == "Edit 30")
        #expect(!back.undoRedo.canUndo && back.undoRedo.canRedo, "the menus follow")
        for _ in 0..<25 { back.redo() }
        #expect(back.document.layers[0].name == "30")
        let new = try document(app, mode, depth, edits: 30)
        #expect(new.history.entries.count == 12)
        app.preferences.setHistoryLimit(100)
        for _ in 0..<40 { front.perform("More") { $0.layers[0].name += "+" } }
        #expect(front.history.entries.count == 52)
    }

    @Test func aLimitChangeLeavesTheEditedDotAlone() throws {
        let app = app()
        let s = try document(app, edits: 20)
        s.markSavedAtCurrentState()
        app.preferences.setHistoryLimit(10)
        #expect(!s.isDirty)
        s.undo()
        #expect(s.isDirty)
        s.redo()
        #expect(!s.isDirty)
        // The saved state is the oldest one and goes; nothing left matches the file.
        s.perform("After") { $0.layers[0].name = "after" }
        for _ in 0..<15 { s.perform("After") { $0.layers[0].name += "." } }
        for _ in 0..<9 { s.undo() }
        #expect(s.isDirty && !s.undoRedo.canUndo)
    }

    /// Edits don't read the preference: a session hears about a change once.
    @Test func editingDoesNotReadThePreference() throws {
        let app = app()
        let s = try document(app, edits: 1)
        let read = Flag()
        withObservationTracking { s.perform("Edit") { $0.layers[0].name = "x" } } onChange: { read.value = true }
        // Only the preference changes; the session is not told.
        app.preferences.onHistoryLimitChange = nil
        app.preferences.setHistoryLimit(400)
        #expect(!read.value)
    }

    // MARK: Windows

    @Test func aDocumentGoesWhereTheChoicesSay() {
        func place(tabs: Bool, fill: Bool, grouped: Bool = false, others: Bool, full: Bool = false) -> DocumentWindowPlacement {
            .choose(asTabs: tabs, fillsScreen: fill, isInTabGroup: grouped, hasDocumentWindow: others, isFullScreen: full)
        }
        #expect(place(tabs: true, fill: true, others: true) == .tab)
        #expect(place(tabs: true, fill: false, others: true) == .tab)
        #expect(place(tabs: true, fill: true, others: false) == .fillScreen)
        #expect(place(tabs: true, fill: false, others: false) == .unchanged)
        #expect(place(tabs: false, fill: true, others: true) == .fillScreen)
        #expect(place(tabs: false, fill: false, others: true) == .unchanged)
        #expect(place(tabs: false, fill: true, others: false) == .fillScreen)
        #expect(place(tabs: false, fill: true, others: true, full: true) == .unchanged)
        for tabs in [true, false] {
            for fill in [true, false] { #expect(place(tabs: tabs, fill: fill, grouped: true, others: true) == .unchanged) }
        }
    }

    private final class Flag: @unchecked Sendable { var value = false }
}
