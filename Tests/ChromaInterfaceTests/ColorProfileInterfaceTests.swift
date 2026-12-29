import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

/// The profile pickers, the Assign and Convert dispatch, Color Settings and the swatch rule.
@MainActor @Suite(.serialized) struct ColorProfileInterfaceTests {
    /// A library over no installed files (so press entries are "not installed"), with throwaway settings.
    private func library(_ label: String, files: [URL] = []) async -> ProfileLibrary {
        let library = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make(label)), files: files)
        await library.ready()
        return library
    }

    private func app(_ library: ProfileLibrary) -> AppModel {
        let app = AppModel()
        app.profileLibrary = library
        return app
    }

    private func finish(_ session: EditorSession) async throws {
        try #require(await eventually { !session.isConvertingMode })
    }

    private func document(_ mode: ColorMode, _ depth: BitDepth) throws -> Document {
        switch mode {
        case .cmyk:
            return Document(size: IntSize(width: 8, height: 8), inkFormat: depth == .eight ? .cmyk8 : .cmyk16,
                            profile: try .generic(), background: .paper(depth == .eight ? .cmyk8 : .cmyk16))
        case .grayscale where depth != .thirtyTwo:
            var d = Document(size: IntSize(width: 8, height: 8), workingProfile: .genericGray(), pixelFormat: depth.pixelFormat, background: .white)
            d.colorMode = .grayscale; d.bitDepth = depth
            return d
        default:
            var d = Document(size: IntSize(width: 8, height: 8), workingProfile: .sRGB, pixelFormat: depth.pixelFormat, background: .white)
            d.colorMode = mode; d.bitDepth = depth
            return d
        }
    }

    // MARK: The gate agrees with the engine

    /// Every catalog entry (and every linear-light variant) at every depth, for New Document, Assign and Convert:
    /// the picker row's state is the gate's, and the gate allows exactly what the engine's checks allow.
    @Test func everyRowMatchesTheEngineAtEveryDepth() async throws {
        let library = await library("gate")
        #expect(library.options.count == ProfileLibrary.entries.count + IncludedPress.all.count)
        for model in [ProfileColorModel.rgb, .gray, .cmyk] {
            let mode = try #require(ProfileGate.mode(for: model))
            for depth in mode.supportedDepths {
                let action = ProfileAction.create(mode, depth)
                let subject = ProfileSubject(mode: mode, depth: depth)
                let list = ProfileListModel(options: library.options, models: [model], action: action, subject: subject)
                // Every entry is listed, except the presses other software would have to install first.
                let listed = library.options(for: model).filter { option in
                    if case .installedOnly? = option.entry?.provenance { return option.isAvailable }
                    return true
                }
                #expect(Set(list.rows.map(\.id)) == Set(listed.map(\.id)))
                for row in list.rows {
                    let option = try #require(library.option(row.id))
                    let engine = engineAllows(option, mode: mode, depth: depth, operation: .createDocument)
                    #expect(row.isEnabled == engine, "\(row.id) at \(depth.rawValue) bits: picker \(row.isEnabled), engine \(engine)")
                    if !row.isEnabled { #expect(row.verdict.short?.isEmpty == false && row.verdict.detail?.isEmpty == false) }
                }
            }
        }
        // Assign and Convert on real documents, compared with the checks the session commands make.
        for (mode, depth) in [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight),
                              (.grayscale, .sixteen), (.cmyk, .eight), (.cmyk, .sixteen)] {
            let doc = try document(mode, depth)
            let subject = ProfileSubject(doc)
            for option in library.options {
                let assign = ProfileGate.decide(option, action: .assign, subject: subject).isAllowed
                let convert = ProfileGate.decide(option, action: .convert, subject: subject).isAllowed
                #expect(assign == sessionAllowsAssign(option, doc), "assign \(option.id) in \(mode) \(depth.rawValue)")
                #expect(convert == sessionAllowsConvert(option, doc), "convert \(option.id) in \(mode) \(depth.rawValue)")
                // The engine's policy never disagrees with an allowed row.
                if convert, let resolution = option.resolution {
                    let dest = try #require(ProfileGate.destination(option.model, action: .convert, subject: subject))
                    #expect(profileCapability(resolution, mode: option.model, depth: dest.1.rawValue, operation: .convertTo) == .allowed)
                }
            }
        }
    }

    /// The engine's policy for a resolved catalog entry, or for the bytes of an included press profile.
    private func capability(_ option: ProfileOption, mode: ProfileColorModel, depth: BitDepth,
                            _ operation: ProfileOperation) -> CapabilityDecision {
        if let resolution = option.resolution { return profileCapability(resolution, mode: mode, depth: depth.rawValue, operation: operation) }
        guard let icc = option.icc else { return .denied("No profile bytes.") }
        return profileCapability(icc, mode: mode, depth: depth.rawValue, operation: operation)
    }

    /// The engine's answer for New Document, asked the way `AppModel.createDocument` and the creation path do.
    private func engineAllows(_ option: ProfileOption, mode: ColorMode, depth: BitDepth, operation: ProfileOperation) -> Bool {
        guard capability(option, mode: option.model, depth: depth, operation) == .allowed else { return false }
        switch option.model {
        case .rgb: return option.working.map { (try? $0.requireRGB(operation, depth: depth)) != nil } ?? false
        case .gray: return option.working.map { (try? $0.requireGray(operation, depth: depth)) != nil } ?? false
        case .cmyk: return option.ink != nil && depth != .thirtyTwo
        default: return false
        }
    }

    /// What the session's assign commands check before they run (`EditorSession+RGBProfile`, `+GrayProfile`).
    private func sessionAllowsAssign(_ option: ProfileOption, _ doc: Document) -> Bool {
        guard ProfileGate.mode(for: option.model) == doc.colorMode else { return false }
        switch option.model {
        case .rgb: return option.working.map { (try? doc.requireRGBProfile($0, operation: .assign)) != nil } ?? false
        case .gray: return option.working.map { (try? doc.requireGrayProfile($0, operation: .assign)) != nil } ?? false
        case .cmyk:
            return option.ink != nil && capability(option, mode: .cmyk, depth: doc.bitDepth, .assign) == .allowed
        default: return false
        }
    }

    /// What the session's conversion commands check: same-mode profile checks, the gray mode destination, and the
    /// engine policy for CMYK destinations.
    private func sessionAllowsConvert(_ option: ProfileOption, _ doc: Document) -> Bool {
        guard let destMode = ProfileGate.mode(for: option.model) else { return false }
        let depth = destMode.clampedDepth(doc.bitDepth)
        switch (doc.colorMode, destMode) {
        case (.rgb, .rgb): return option.working.map { (try? doc.requireRGBProfile($0, operation: .convertTo)) != nil } ?? false
        case (.grayscale, .grayscale): return option.working.map { (try? doc.requireGrayProfile($0, operation: .convertTo)) != nil } ?? false
        case (.rgb, .grayscale), (.grayscale, .rgb):
            return option.working.map { (try? doc.grayModeDestination(to: destMode, depth: depth, profile: $0)) != nil } ?? false
        case (.cmyk, .rgb): return option.working.map { (try? $0.requireRGB(.convertTo, depth: depth)) != nil } ?? false
        case (.cmyk, .grayscale): return option.working.map { (try? $0.requireGray(.convertTo, depth: depth)) != nil } ?? false
        case (_, .cmyk):
            return option.ink != nil && capability(option, mode: .cmyk, depth: depth, .convertTo) == .allowed
        default: return false
        }
    }

    @Test func shortReasonsArePlain() async throws {
        let library = await library("reasons")
        func short(_ id: String, _ action: ProfileAction, _ subject: ProfileSubject) throws -> String? {
            ProfileGate.decide(try #require(library.option(id)), action: action, subject: subject).short
        }
        let rgb32 = ProfileSubject(mode: .rgb, depth: .thirtyTwo)
        #expect(try short("rgb.srgb", .create(.rgb, .thirtyTwo), rgb32) == "Needs 8 or 16 bits")
        #expect(try short("rgb.srgb.linear", .create(.rgb, .thirtyTwo), rgb32) == nil)
        #expect(try short("press.fogra39", .create(.cmyk, .eight), ProfileSubject(mode: .cmyk, depth: .eight)) == "Not installed on this Mac")
        #expect(try short("video.2100-pq", .create(.rgb, .sixteen), ProfileSubject(mode: .rgb, depth: .sixteen)) == "Not supported yet")
        #expect(try short("system.cmyk", .create(.cmyk, .sixteen), ProfileSubject(mode: .cmyk, depth: .sixteen)) == nil)
        #expect(try short("gray.gain-20", .convert, ProfileSubject(mode: .rgb, depth: .thirtyTwo)) == "Needs 8 or 16 bits")
        // Bitmap and Lab documents have nothing to assign or convert.
        #expect(ProfileGate.unmanagedReason(ProfileSubject(mode: .lab, depth: .eight)) != nil)
        #expect(ProfileGate.unmanagedReason(ProfileSubject(mode: .bitmap, depth: .one)) != nil)
    }

    @Test func searchMatchesNamesConditionsAndPublishers() async throws {
        let library = await library("search")
        let list = ProfileListModel(options: library.options, models: [.cmyk], action: .create(.cmyk, .eight),
                                    subject: ProfileSubject(mode: .cmyk, depth: .eight))
        #expect(Set(list.filtered("fogra39").rows.map(\.id)) == ["included.fogra39", "press.eci-39"])
        #expect(list.filtered("eci coated").rows.contains { $0.id == "press.eci-39" })
        #expect(list.filtered("generic").rows.map(\.id) == ["system.cmyk"])
        #expect(list.sections.first?.title == "Built into macOS")
        let rgb = ProfileListModel(options: library.options, models: [.rgb], action: .create(.rgb, .eight),
                                   subject: ProfileSubject(mode: .rgb, depth: .eight))
        #expect(rgb.filtered("ADOBE rgb").rows.first?.id == "rgb.1998")
        #expect(rgb.filtered("srgb").rows.contains { $0.id == "rgb.srgb.linear" })
    }

    // MARK: New Document

    @Test func newDocumentNeverKeepsAnInvalidProfile() async throws {
        let library = await library("newdoc")
        let settings = library.settings
        func choice(_ current: String?, _ mode: ColorMode, _ depth: BitDepth) -> String? {
            NewDocumentProfileChoice.valid(current, library: library, settings: settings, mode: mode, depth: depth)
        }
        #expect(choice("rgb.srgb", .rgb, .eight) == "rgb.srgb")
        #expect(choice("rgb.srgb", .rgb, .thirtyTwo) == "rgb.srgb.linear")
        #expect(choice("rgb.prophoto", .rgb, .thirtyTwo) == "rgb.prophoto.linear")
        #expect(choice("video.2100-pq", .rgb, .sixteen) == "rgb.srgb")
        #expect(choice("rgb.srgb", .cmyk, .eight) == "system.cmyk")
        #expect(choice("press.fogra39", .cmyk, .sixteen) == "system.cmyk")
        #expect(choice(nil, .grayscale, .sixteen) == "system.gray-22")
        #expect(choice("gray.gain-20", .grayscale, .eight) == "gray.gain-20")
        #expect(choice("gray.gain-20", .grayscale, .thirtyTwo) == nil)
        #expect(choice("rgb.srgb", .lab, .eight) == nil)
        // Every mode and depth lands on an allowed profile.
        for mode in [ColorMode.rgb, .grayscale, .cmyk] {
            for depth in mode.supportedDepths {
                for start in library.options.map(\.id) + [nil] as [String?] {
                    guard let id = choice(start, mode, depth), let option = library.option(id) else { continue }
                    #expect(ProfileGate.decide(option, action: .create(mode, depth), subject: ProfileSubject(mode: mode, depth: depth)).isAllowed)
                }
            }
        }
    }

    @Test func newDocumentsCreateInTheChosenProfile() async throws {
        let library = await library("create")
        let app = app(library)
        let dot = try #require(library.option("gray.gain-20")?.working)
        var spec = NewDocumentSpec(name: "Gray", size: IntSize(width: 32, height: 32), resolution: 72, workingProfile: dot,
                                   background: .white, colorMode: .grayscale, bitDepth: .sixteen, pixelAspectRatio: .square)
        let gray = app.createDocument(spec)
        #expect(gray.document.colorProfile.digest == dot.digest)
        let linear = try #require(library.option("rgb.1998.linear")?.working)
        spec.workingProfile = linear; spec.colorMode = .rgb; spec.bitDepth = .thirtyTwo
        let rgb = app.createDocument(spec)
        #expect(rgb.document.colorProfile.digest == linear.digest)
        #expect(rgb.document.pixelFormat == .rgba32f)
        let generic = try #require(library.option("system.cmyk")?.ink)
        let cmyk = try app.createInkDocument(spec, profile: generic)
        #expect(cmyk.document.cmykProfile?.digest == generic.digest)
        for s in [gray, rgb, cmyk] { app.close(s) }
    }

    // MARK: Assign and Convert through the session

    @Test func assignAndConvertInEveryModeFromTheDialogEntryPoints() async throws {
        let library = await library("commands")
        let app = app(library)
        let settings = InkConversionSettings()

        // RGB: assign keeps numbers; convert to Dot Gain 20% changes the mode to Grayscale.
        let rgb = app.createDocument(NewDocumentSpec(size: IntSize(width: 64, height: 64), background: .custom(RGBA(r: 0.2, g: 0.5, b: 0.8))))
        let before = rgb.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 3, y: 3))
        rgb.assignProfile(try #require(library.option("rgb.prophoto")))
        try await finish(rgb)
        #expect(rgb.document.colorProfile.digest == library.option("rgb.prophoto")?.digest)
        #expect(rgb.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 3, y: 3)) == before)
        #expect(rgb.history.current.name == "Assign Profile")
        rgb.convertProfile(try #require(library.option("gray.gain-20")), settings: settings)
        try await finish(rgb)
        #expect(rgb.document.colorMode == .grayscale)
        #expect(rgb.document.colorProfile.digest == library.option("gray.gain-20")?.digest)
        rgb.undo()
        #expect(rgb.document.colorMode == .rgb)

        // RGB → CMYK, then CMYK → CMYK assign, then CMYK → RGB into Adobe RGB and CMYK → Gray.
        rgb.convertProfile(try #require(library.option("system.cmyk")), settings: settings)
        try await finish(rgb)
        #expect(rgb.document.colorMode == .cmyk)
        let located = try ProfileFixtures.cmykFile(description: "Coated FOGRA39 (ISO 12647-2:2004)")
        let fogra = try #require(await library.locate("press.fogra39", at: located))
        #expect(fogra.isAvailable)
        rgb.assignProfile(fogra)
        try await finish(rgb)
        #expect(rgb.document.cmykProfile?.name == "Coated FOGRA39 (ISO 12647-2:2004)")
        rgb.convertProfile(try #require(library.option("rgb.1998")), settings: settings)
        try await finish(rgb)
        #expect(rgb.document.colorMode == .rgb)
        #expect(rgb.document.colorProfile.digest == library.option("rgb.1998")?.digest)
        rgb.undo()
        rgb.convertProfile(try #require(library.option("gray.gamma22")), settings: InkConversionSettings(intent: .perceptual, compensateBlack: false))
        try await finish(rgb)
        #expect(rgb.document.colorMode == .grayscale)
        #expect(rgb.document.colorProfile.digest == library.option("gray.gamma22")?.digest)

        // Grayscale → RGB into Display P3.
        rgb.convertProfile(try #require(library.option("rgb.display-p3")), settings: settings)
        try await finish(rgb)
        #expect(rgb.document.colorMode == .rgb)
        #expect(rgb.document.colorProfile.digest == library.option("rgb.display-p3")?.digest)

        // A refused choice leaves the document alone and says why.
        let steps = rgb.history.currentIndex
        rgb.assignProfile(try #require(library.option("video.2100-pq")))
        rgb.convertProfile(try #require(library.option("press.swop-3v2")), settings: settings)
        try await finish(rgb)
        #expect(rgb.history.currentIndex == steps)
        #expect(rgb.statusMessage?.isEmpty == false)
        app.close(rgb)
    }

    @Test func cancellingAConversionKeepsTheDocument() async throws {
        let library = await library("cancel")
        let app = app(library)
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 4000, height: 3000), background: .custom(RGBA(r: 0.3, g: 0.6, b: 0.2)),
                                                         bitDepth: .sixteen))
        // Make every tile distinct so the conversion has real work.
        session.perform("Noise") { doc in
            doc.updateLayer(doc.layers[0].id) { layer in
                layer.withPixels { raster in
                    var buffer = PixelBuffer(width: 4000, height: 3000)
                    for y in stride(from: 0, to: 3000, by: 7) { for x in stride(from: 0, to: 4000, by: 5) {
                        buffer.setPixel(x, y, SIMD4(Float(x % 255) / 255, Float(y % 255) / 255, 0.5, 1))
                    } }
                    raster.write(buffer, atDocument: .zero)
                }
            }
        }
        let steps = session.history.currentIndex
        let digest = session.document.colorProfile.digest
        session.convertProfile(try #require(library.option("rgb.prophoto")), settings: InkConversionSettings())
        #expect(session.isConvertingMode)
        #expect(session.cancelRunningConversion())
        try await finish(session)
        #expect(session.history.currentIndex == steps)
        #expect(session.document.colorProfile.digest == digest)
        #expect(!session.cancelRunningConversion())
        app.close(session)
    }

    @Test func modeChangesUseColorSettings() async throws {
        let library = await library("mode")
        let app = app(library)
        library.settings.setProfileID("rgb.1998", for: .rgb)
        library.settings.setProfileID("gray.gain-15", for: .gray)
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 32, height: 32), background: .white))
        session.changeMode(to: .grayscale, depth: .eight)
        try await finish(session)
        #expect(session.document.colorProfile.digest == library.option("gray.gain-15")?.digest)
        session.changeMode(to: .rgb, depth: .sixteen)
        try await finish(session)
        #expect(session.document.colorProfile.digest == library.option("rgb.1998")?.digest)
        session.changeMode(to: .cmyk, depth: .eight)
        try await finish(session)
        #expect(session.document.cmykProfile?.digest == (try CMYKProfile.generic()).digest)
        app.close(session)
    }

    /// Without a Grayscale default to convert to, the fallback still uses the chosen intent and black point setting.
    @Test func grayscaleFallbackUsesTheConversionSettings() async throws {
        let app = app(await library("gray-fallback"))
        // Absolute colorimetric keeps this profile's dim white. Relative colorimetric maps it to the gray profile's.
        let dim = try WorkingColorProfile(bytes: ProfileFixtures.scalingWhite(WorkingColorProfile.sRGB.bytes, by: 0.5), origin: .assigned)
        let doc = Document(size: IntSize(width: 8, height: 8), workingProfile: dim, background: RGBA(r: 0.2, g: 0.35, b: 0.8))
        let session = EditorSession(document: doc, name: "Fallback", app: app)
        let settings = InkConversionSettings(intent: .absoluteColorimetric, compensateBlack: false)
        func code(_ document: Document) -> SIMD4<Float>? { document.layers[0].raster?.pixel(atDocument: .zero) }
        let expected = code(try doc.convertingGrayMode(to: .grayscale, depth: .eight, intent: settings.intent, compensateBlack: false))
        #expect(expected != code(try doc.convertingGrayMode(to: .grayscale, depth: .eight)), "the settings matter for this color")
        session.convertMode(to: .grayscale, depth: .eight, settings: settings)
        try await finish(session)
        #expect(session.document.colorMode == .grayscale && code(session.document) == expected)
    }

    // MARK: Color Settings

    @Test func untaggedInksKeepTheirPolicyWithACustomWorkingSpace() async throws {
        let library = await library("untagged-inks")
        let file = try ProfileFixtures.cmykFile(description: "Coated FOGRA39 (ISO 12647-2:2004)")
        try #require(await library.locate("press.fogra39", at: file)?.isAvailable == true)
        library.settings.setProfileID("press.fogra39", for: .cmyk)
        let app = app(library)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".psd")
        defer { try? FileManager.default.removeItem(at: url) }
        // One CMYK pixel with resource 1041 and no ICC.
        var bytes = Data("8BPS".utf8) + Data([0, 1]) + Data(count: 6)
        bytes += [0, 4, 0, 0, 0, 1, 0, 0, 0, 1, 0, 8, 0, 4, 0, 0, 0, 0, 0, 0, 0, 14]
        bytes += Data("8BIM".utf8) + Data([4, 17, 0, 0, 0, 0, 0, 1, 1, 0])
        bytes += [0, 0, 0, 0, 0, 0, 1, 2, 3, 4]
        try bytes.write(to: url)
        let doc = app.assumedProfiles.applied(to: try DocumentIO.read(from: url))
        #expect(doc.cmykProfile?.bytes == (try Data(contentsOf: file)))
        #expect(DocumentProfileFacts(doc).untagged)
        #expect(ExportFormat.psb.fixedProfileSetting(for: doc) == false)
        let session = EditorSession(document: doc, name: "Ink", app: app)
        session.assignInkProfile(try CMYKProfile(bytes: CMYKProfile.generic().bytes, origin: .assigned))
        #expect(!DocumentProfileFacts(session.document).untagged)
        #expect(ExportFormat.psb.fixedProfileSetting(for: session.document) == true)
    }

    @Test func colorSettingsPersistAndRememberLocatedFiles() async throws {
        let defaults = TestDefaults.make("settings")
        let settings = ColorSettings(defaults: defaults)
        #expect(settings.profileID(for: .rgb) == "rgb.srgb")
        #expect(settings.profileID(for: .gray) == "system.gray-22")
        #expect(settings.profileID(for: .cmyk) == "system.cmyk")
        #expect(settings.intent == .relativeColorimetric && settings.compensateBlack)
        settings.setProfileID("rgb.prophoto", for: .rgb)
        settings.setProfileID("rgb.1998", for: .cmyk) // wrong model: ignored
        settings.intent = .perceptual
        settings.compensateBlack = false
        let file = try ProfileFixtures.cmykFile(description: "Coated FOGRA39 (ISO 12647-2:2004)")
        let library = ProfileLibrary(settings: settings, files: [])
        try #require(await library.locate("press.fogra39", at: file)?.isAvailable == true)
        settings.setProfileID("press.fogra39", for: .cmyk)

        // Stored values are catalog IDs and a findable file.
        #expect(defaults.string(forKey: ColorSettings.Key.rgbProfile) == "rgb.prophoto")
        #expect(defaults.string(forKey: ColorSettings.Key.cmykProfile) == "press.fogra39")
        #expect(defaults.string(forKey: ColorSettings.Key.intent) == "perceptual")

        let reread = ColorSettings(defaults: defaults)
        #expect(reread.profileID(for: .rgb) == "rgb.prophoto")
        #expect(reread.profileID(for: .cmyk) == "press.fogra39")
        #expect(reread.intent == .perceptual && !reread.compensateBlack)
        #expect(reread.locatedFiles["press.fogra39"]?.path == file.path)
        #expect(reread.resolvedDefault(for: .cmyk) != nil)
        let relaunched = ProfileLibrary(settings: reread, files: [])
        await relaunched.ready()
        #expect(relaunched.option("press.fogra39")?.isAvailable == true)

        // The remembered file disappears: the entry is unavailable again, says so, and offers Locate.
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        let afterDelete = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        await afterDelete.ready()
        let missing = try #require(afterDelete.option("press.fogra39"))
        #expect(!missing.isAvailable)
        #expect(missing.rememberedFileProblem != nil)
        #expect(ProfileGate.decide(missing, action: .create(.cmyk, .eight), subject: ProfileSubject(mode: .cmyk, depth: .eight)).short
                == "Not installed on this Mac")
        if case .locateFile = missing.recovery {} else { Issue.record("Expected Locate Profile…") }
        #expect(ColorSettings(defaults: defaults).resolvedDefault(for: .cmyk) == nil)

        // An unknown stored ID falls back to the factory default.
        defaults.set("rgb.removed", forKey: ColorSettings.Key.rgbProfile)
        #expect(ColorSettings(defaults: defaults).profileID(for: .rgb) == "rgb.srgb")
    }

    /// The presses Chroma ships work with nothing else installed: listed, usable as the default, and saved by ID.
    @Test func includedPressesNeedNoOtherSoftware() async throws {
        let library = await library("included")
        let list = ProfileListModel(options: library.options, models: [.cmyk], action: .create(.cmyk, .eight),
                                    subject: ProfileSubject(mode: .cmyk, depth: .eight))
        for press in IncludedPress.all {
            let option = try #require(library.option(press.id)), row = try #require(list.rows.first { $0.id == press.id })
            #expect(option.isAvailable && option.ink != nil && row.isEnabled && row.recovery == .none)
            #expect(option.icc?.description == press.name, "the list shows the name documents carry")
            #expect(row.source == "Included with Chroma")
            #expect(library.familiarName(digest: try #require(option.digest)) == press.name)
        }
        #expect(!list.rows.contains { $0.verdict.short == "Not installed on this Mac" && $0.id == "press.fogra39" })

        let defaults = TestDefaults.make("included-default")
        ColorSettings(defaults: defaults).setProfileID("included.fogra39", for: .cmyk)
        let settings = ColorSettings(defaults: defaults)
        #expect(settings.profileID(for: .cmyk) == "included.fogra39")
        let fresh = ProfileLibrary(settings: settings, files: [])
        #expect(fresh.optionNow("included.fogra39")?.isAvailable == true, "usable before the catalog is resolved")
        let app = app(fresh)
        let session = app.createDocument(NewDocumentSpec(size: IntSize(width: 32, height: 32), background: .white))
        session.changeMode(to: .cmyk, depth: .eight)
        try await finish(session)
        #expect(session.document.cmykProfile?.appleProfile.digest == library.option("included.fogra39")?.digest)
        app.close(session)
    }

    @Test func locatingTheWrongFileIsRefused() async throws {
        let library = await library("wrong")
        let wrong = try ProfileFixtures.cmykFile(description: "Some Other Press")
        let result = try #require(await library.locate("press.fogra39", at: wrong))
        #expect(!result.isAvailable)
        #expect(library.settings.locatedFiles["press.fogra39"] == nil)
        #expect(library.option("press.fogra39")?.isAvailable == false)
        // A standards-body entry checks the publisher's fingerprint too, so a copy with the right name is refused.
        let impostor = try ProfileFixtures.cmykFile(description: "ISO Coated v2 (ECI)")
        #expect(await library.locate("press.eci-39", at: impostor)?.isAvailable == false)
    }

    @Test func installedFilesAreFoundAndSeveralMatchesAskForAChoice() async throws {
        let one = try ProfileFixtures.cmykFile(description: "Coated FOGRA39 (ISO 12647-2:2004)", name: "A.icc")
        var other = try ProfileFixtures.cmyk(description: "Coated FOGRA39 (ISO 12647-2:2004)")
        other.append(contentsOf: [0, 0, 0, 0]) // different bytes, same description
        let two = one.deletingLastPathComponent().appendingPathComponent("B.icc")
        try other.write(to: two)
        let single = await library("installed", files: [one])
        #expect(single.option("press.fogra39")?.isAvailable == true)
        #expect(ProfileListModel.source(try #require(single.option("press.fogra39"))) == "A.icc")
        let both = await library("ambiguous", files: [one, two])
        let row = try #require(ProfileListModel(options: both.options, models: [.cmyk], action: .create(.cmyk, .eight),
                                                subject: ProfileSubject(mode: .cmyk, depth: .eight)).rows.first { $0.id == "press.fogra39" })
        #expect(row.verdict.short == "Several files match")
        if case .choose(let urls) = row.recovery { #expect(Set(urls.map(\.lastPathComponent)) == ["A.icc", "B.icc"]) }
        else { Issue.record("Expected a choice of files") }
        #expect(await both.locate("press.fogra39", at: two)?.isAvailable == true)
        #expect(both.option("press.fogra39")?.file?.lastPathComponent == "B.icc")
        try? FileManager.default.removeItem(at: one.deletingLastPathComponent())
    }

    @Test func filesWithoutAProfileUseColorSettings() async throws {
        let library = await library("assume")
        let app = app(library)
        library.settings.setProfileID("rgb.1998", for: .rgb)
        var untagged = Document(size: IntSize(width: 4, height: 4), workingProfile: .system(.sRGB, origin: .assumed), background: .white)
        let assumed = app.assumedProfiles.applied(to: untagged)
        #expect(assumed.colorProfile.digest == library.option("rgb.1998")?.digest)
        #expect(assumed.colorProfile.origin == .assumed)
        #expect(assumed.layers[0].raster?.pixel(atDocument: .zero) == untagged.layers[0].raster?.pixel(atDocument: .zero))
        // A file that embedded sRGB keeps it.
        untagged.colorProfile = .system(.sRGB, origin: .embedded)
        #expect(app.assumedProfiles.applied(to: untagged).colorProfile.digest == WorkingColorProfile.sRGB.digest)
        #expect(DocumentProfileFacts(assumed).note?.hasPrefix("Assumed") == true)
        #expect(DocumentProfileFacts(assumed).label.hasSuffix("(assumed)"))
    }

    // MARK: Swatches and pickers

    @Test func swatchesAreSRGBAndConvertIntoTheDocument() throws {
        let adobe = InterfaceColors.working(.adobeRGB)
        let red = RGBA(r: 1, g: 0, b: 0)
        let inAdobe = adobe.fromSwatch(red)
        #expect(inAdobe.r < 0.9 && inAdobe.g < 0.05) // sRGB red is inside Adobe RGB
        let back = adobe.toSwatch(inAdobe)
        #expect(abs(back.r - 1) < 0.01 && abs(back.g) < 0.01 && abs(back.b) < 0.01)
        for mode in [ColorMode.lab, .bitmap, .grayscale] {
            let projected = InterfaceColors.projected(.adobeRGB, mode)
            #expect(projected.fromSwatch(red) == inAdobe && projected.toSwatch(inAdobe) == back, "\(mode)")
        }
        // In an sRGB document and in CMYK the numbers are already sRGB.
        #expect(InterfaceColors.working(.sRGB).fromSwatch(red) == red)
        #expect(InterfaceColors.sRGB.toSwatch(red) == red)
        // Grayscale previews show the gray the document will get.
        let gray = InterfaceColors.gray(.genericGray())
        #expect(gray.fromSwatch(red) == red)
        var doc = Document(size: IntSize(width: 2, height: 2), workingProfile: .genericGray(), background: .white)
        doc.colorMode = .grayscale
        if case .gray = DocumentProfileFacts(doc).interface {} else { Issue.record("Expected gray previews") }
        let rgbDoc = Document(size: IntSize(width: 2, height: 2), workingProfile: .adobeRGB, background: .white)
        #expect(DocumentProfileFacts(rgbDoc).interface == .working(.adobeRGB))
    }
}
