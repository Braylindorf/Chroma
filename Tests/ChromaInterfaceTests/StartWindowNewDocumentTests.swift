import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Observation
import Testing

/// File ▸ New (units, templates, color modes, saved-template compatibility) and Start window projects.
@MainActor
@Suite struct NewDocumentUnitsAndTemplatesTests {
    @Test func pointsAndPicasConvert() {
        // 72 pt = 6 pc = 1 in = 300 px at 300 ppi.
        #expect(LengthUnit.points.toPixels(72, resolution: 300, reference: 0) == 300)
        #expect(LengthUnit.picas.toPixels(6, resolution: 300, reference: 0) == 300)
        #expect(LengthUnit.points.fromPixels(2550, resolution: 300, reference: 0) == 612)   // Letter width in points
        #expect(LengthUnit.picas.fromPixels(3300, resolution: 300, reference: 0) == 66)     // Letter height in picas
        for unit in LengthUnit.documentUnits {
            let px = unit.toPixels(unit.fromPixels(1234.5, resolution: 240, reference: 0), resolution: 240, reference: 0)
            #expect(abs(px - 1234.5) < 1e-9, "\(unit) round trip")
        }
        #expect(!LengthUnit.documentUnits.contains(.percent))
        #expect(LengthUnit.documentUnits.contains(.points) && LengthUnit.documentUnits.contains(.picas))
    }

    @Test func resolutionUnitsConvert() {
        #expect(ResolutionUnit.pixelsPerInch.fromPPI(300) == 300)
        #expect(abs(ResolutionUnit.pixelsPerCentimeter.fromPPI(300) - 118.110_236) < 1e-5)
        #expect(abs(ResolutionUnit.pixelsPerCentimeter.toPPI(118.110_236_22) - 300) < 1e-6)
        #expect(ResolutionUnit.pixelsPerCentimeter.suffix == "px/cm")
    }

    @Test func builtInTemplatesUseTheirTradeUnits() {
        func find(_ c: TemplateCategory, _ name: String) -> DocumentTemplate? { c.builtIns.first { $0.name == name } }
        let letter = find(.print, "Letter")
        #expect(letter?.unit == .inches)
        #expect(letter?.width == 2550 && letter?.height == 3300 && letter?.resolution == 300)
        #expect(letter?.sizeSummary == "8.5 × 11 in")
        #expect(TemplateCategory.print.builtIns.first?.name == "Letter")   // US sizes first
        let card = find(.print, "Business Card")
        #expect(card?.width == 1050 && card?.height == 600 && card?.sizeSummary == "3.5 × 2 in")
        #expect(find(.print, "Poster 18 × 24")?.sizeSummary == "18 × 24 in")
        let a4 = find(.print, "A4")
        #expect(a4?.unit == .millimeters)
        #expect(a4?.width == 2480 && a4?.height == 3508)
        #expect(a4?.sizeSummary == "210 × 297 mm")   // reads back exactly, not 209.97
        for c in [TemplateCategory.web, .social, .mobile, .video] {
            for t in c.builtIns { #expect(t.unit == .pixels, "\(c.title) ▸ \(t.name)") }
        }
        for c in [TemplateCategory.print, .photo, .art] {
            for t in c.builtIns where t.unit.isPhysical { #expect(t.resolution == 300, "\(c.title) ▸ \(t.name)") }
        }
        for c in TemplateCategory.allCases {
            for t in c.builtIns {
                #expect(t.pixelAspectRatio.isSquare && t.colorMode == .rgb && t.bitDepth == .eight)
                #expect(t.resolutionUnit == .pixelsPerInch)
            }
        }
        #expect(find(.photo, "Portrait 8 × 10")?.sizeSummary == "8 × 10 in")
        #expect(find(.art, "Comic Page (Bleed)")?.sizeSummary == "6.875 × 10.438 in")
    }

    @Test func colorModesOfferOnlyTheirDepths() {
        #expect(ColorMode.bitmap.supportedDepths == [.one])
        #expect(ColorMode.grayscale.supportedDepths == [.eight, .sixteen, .thirtyTwo])
        #expect(ColorMode.rgb.supportedDepths == [.eight, .sixteen, .thirtyTwo])
        #expect(ColorMode.cmyk.supportedDepths == [.eight, .sixteen])
        #expect(ColorMode.lab.supportedDepths == [.eight, .sixteen])
        // Switching modes clamps the depth (what the dialog does on a mode change).
        #expect(ColorMode.cmyk.clampedDepth(.thirtyTwo) == .sixteen)
        #expect(ColorMode.bitmap.clampedDepth(.sixteen) == .one)
        #expect(ColorMode.grayscale.clampedDepth(.one) == .eight)
        #expect(ColorMode.rgb.clampedDepth(.sixteen) == .sixteen)
        // A template can't hold an impossible pair either.
        let t = DocumentTemplate(name: "x", width: 10, height: 10, resolution: 72, colorMode: .lab, bitDepth: .thirtyTwo)
        #expect(t.bitDepth == .sixteen)
        #expect(t.pixelFormat == .rgba16u)
        #expect(DocumentTemplate(name: "b", width: 10, height: 10, resolution: 72, colorMode: .bitmap).pixelFormat == .rgba8)
        // RGB, CMYK and 8- and 16-bit Grayscale offer profiles. The other modes explain their fixed spaces.
        #expect(NewDocumentDialog.profileUnavailableReason(.rgb) == nil)
        #expect(NewDocumentDialog.profileUnavailableReason(.cmyk) == nil)
        #expect(NewDocumentDialog.profileUnavailableReason(.grayscale, depth: .sixteen) == nil)
        #expect(NewDocumentDialog.profileUnavailableReason(.grayscale, depth: .thirtyTwo) != nil)
        for m in [ColorMode.bitmap, .lab] { #expect(NewDocumentDialog.profileUnavailableReason(m) != nil) }
    }

    @Test func footerReflectsModeAndDepth() {
        #expect(NewDocumentSummary.imageBytes(width: 1920, height: 1080, mode: .rgb, depth: .eight, alpha: false) == 6_220_800)
        #expect(NewDocumentSummary.imageBytes(width: 1920, height: 1080, mode: .rgb, depth: .sixteen, alpha: false) == 12_441_600)
        #expect(NewDocumentSummary.imageBytes(width: 100, height: 100, mode: .cmyk, depth: .eight, alpha: false) == 40_000)
        #expect(NewDocumentSummary.imageBytes(width: 100, height: 100, mode: .grayscale, depth: .thirtyTwo, alpha: false) == 40_000)
        #expect(NewDocumentSummary.imageBytes(width: 9, height: 2, mode: .bitmap, depth: .one, alpha: false) == 4)
        #expect(NewDocumentSummary.imageBytes(width: 10, height: 10, mode: .rgb, depth: .eight, alpha: true) == 400)
        let letter = DocumentTemplate.physical("Letter", 8.5, 11, .inches, ppi: 300)
        var cmyk = letter
        cmyk.colorMode = .cmyk; cmyk.bitDepth = .sixteen
        let text = NewDocumentSummary(cmyk).text
        #expect(text.hasPrefix("2550 × 3300 px · 8.5 × 11 in · CMYK 16-bit · "), "\(text)")
    }

    @Test func resolutionChangesKeepPhysicalSizes() {
        // Letter at 300 ppi → 150 ppi in inches: still 8.5 × 11 in, half the pixels.
        func pixels(_ w: Double, _ h: Double, from old: Double, to new: Double, unit: LengthUnit) -> (Double, Double) {
            var scaling = ResolutionScaling()
            return scaling.size(w, h, from: old, to: new, unit: unit) { clamp($0, 1, maxDocumentSide) }
        }
        let (w, h) = pixels(2550, 3300, from: 300, to: 150, unit: .inches)
        #expect(w == 1275 && h == 1650)
        // In pixels the pixels stay.
        let (pw, ph) = pixels(1920, 1080, from: 72, to: 300, unit: .pixels)
        #expect(pw == 1920 && ph == 1080)
        // Typed in px/cm: 118.11 px/cm is 300 ppi.
        let ppi = ResolutionUnit.pixelsPerCentimeter.toPPI(118.11)
        let (mw, _) = pixels(2480.3, 3507.9, from: 300, to: ppi, unit: .millimeters)
        #expect(abs(LengthUnit.millimeters.fromPixels(mw, resolution: ppi, reference: 0) - 210) < 0.01)
    }

    @Test func templateMatchingIsToThePixel() {
        let a4 = DocumentTemplate.physical("A4", 210, 297, .millimeters, ppi: 300)
        var settings = a4
        settings.unit = .inches   // same size shown in another unit still matches
        #expect(NewDocumentSummary.matches(settings, a4, everySetting: false))
        settings.exactWidth += 1
        #expect(!NewDocumentSummary.matches(settings, a4, everySetting: false))
        var saved = a4
        saved.background = .custom
        saved.customBackground = RGBA(r: 1, g: 0, b: 0, a: 1)
        var same = saved
        #expect(NewDocumentSummary.matches(same, saved, everySetting: true))
        same.customBackground = .white
        #expect(!NewDocumentSummary.matches(same, saved, everySetting: true))
        same = saved
        same.pixelAspectRatio = PixelAspectRatio.presets[1]
        #expect(!NewDocumentSummary.matches(same, saved, everySetting: true))
    }

    @Test func oldSavedTemplatesStillDecode() throws {
        let old = """
        [{"id":"6F1C9B1E-4C1A-4F0E-9E55-2B7B8D9E0A11","name":"Old Poster","width":5400,"height":7200,"resolution":300,
          "colorProfile":"displayP3","pixelFormat":"rgba16f","background":"backgroundColor","created":700000000},
         {"name":"Broken","width":"not a number"},
         {"id":"0B4AE5E1-6E0E-4A86-9E3C-6E6F3E58F3B2","name":"Plain","width":800,"height":600,"resolution":72,
          "colorProfile":"sRGB","pixelFormat":"rgba8","background":"transparent","created":700000000}]
        """
        let defaults = TestDefaults.make("templates-legacy")
        defaults.set(Data(old.utf8), forKey: DocumentTemplates.key)
        let list = DocumentTemplates(defaults: defaults).saved
        #expect(list.count == 2)   // the unreadable entry is skipped, not the whole list
        let poster = try #require(list.first)
        #expect(poster.name == "Old Poster")
        #expect(poster.width == 5400 && poster.height == 7200)
        #expect(poster.unit == .pixels && poster.resolutionUnit == .pixelsPerInch)
        #expect(poster.colorMode == .rgb && poster.bitDepth == .sixteen)
        #expect(poster.pixelFormat == .rgba16u)
        let saved = try JSONEncoder().encode(poster)
        let legacy = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(legacy["pixelFormat"] as? String == "rgba16f")
        #expect(poster.colorProfile == .displayP3)
        #expect(poster.background == .custom && poster.customBackground == .white)
        #expect(poster.pixelAspectRatio == .square)
        #expect(list[1].background == .transparent && list[1].bitDepth == .eight)
    }

    @Test func partialAndUnreadableTemplateListsAreKeptAcrossEdits() throws {
        let defaults = TestDefaults.make("templates-unreadable")
        let key = DocumentTemplates.key, backup = key + ".unreadable"
        let mixed = Data("""
        [{"name":"Keep","width":10,"height":10},
         {"name":"Future","width":12,"height":12,"grayICCVersion":2}]
        """.utf8)
        defaults.set(mixed, forKey: key)
        let list = DocumentTemplates(defaults: defaults)
        let keep = try #require(list.saved.first)
        #expect(list.saved.map(\.name) == ["Keep"])
        #expect(defaults.object(forKey: backup) == nil)
        list.rename(keep.id, to: "Rename")
        #expect(defaults.array(forKey: backup) as? [Data] == [mixed])
        let reloaded = DocumentTemplates(defaults: defaults)
        let added = reloaded.add(keep)
        reloaded.remove(added.id)
        #expect(DocumentTemplates(defaults: defaults).saved.map(\.name) == ["Rename"])
        #expect(defaults.array(forKey: backup) as? [Data] == [mixed])

        let damaged = Data("[{".utf8)
        defaults.set(damaged, forKey: key)
        let empty = DocumentTemplates(defaults: defaults)
        #expect(empty.saved.isEmpty)
        empty.add(keep)
        #expect(defaults.array(forKey: backup) as? [Data] == [mixed, damaged])
        #expect(DocumentTemplates(defaults: defaults).saved.map(\.name) == ["Keep"])
    }

    @Test func savedTemplatesRememberUnitsAndCustomColor() throws {
        let defaults = TestDefaults.make("templates-units")
        let red = RGBA(r: 0.8, g: 0.1, b: 0.1, a: 1)
        var t = DocumentTemplate.physical("Flyer", 5.5, 8.5, .inches, ppi: 300)
        t.resolutionUnit = .pixelsPerCentimeter
        t.colorMode = .cmyk; t.bitDepth = .sixteen
        t.pixelAspectRatio = PixelAspectRatio.presets[2]
        t.background = .custom; t.customBackground = red
        DocumentTemplates(defaults: defaults).add(t)
        #expect(defaults.object(forKey: DocumentTemplates.key + ".unreadable") == nil)
        let back = try #require(DocumentTemplates(defaults: defaults).saved.first)
        #expect(back.unit == .inches && back.sizeSummary == "5.5 × 8.5 in")
        #expect(back.resolutionUnit == .pixelsPerCentimeter)
        #expect(back.colorMode == .cmyk && back.bitDepth == .sixteen)
        #expect(back.pixelAspectRatio == PixelAspectRatio.presets[2])
        #expect(back.background == .custom && back.customBackground == red)
        #expect(back.background.contents(custom: back.customBackground) == .custom(red))
        // Written so an older build can still read it: whole pixels, a pixel format, `backgroundColor`.
        let json = try #require(defaults.data(forKey: DocumentTemplates.key)).utf8String
        #expect(json.contains("\"backgroundColor\"") && json.contains("\"pixelFormat\":\"rgba16f\"") && json.contains("\"width\":1650"))
    }
}

/// Start window ▸ Projects.
@MainActor
@Suite struct ProjectLibraryTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func library() -> ProjectLibrary { ProjectLibrary(storeURL: dir.appendingPathComponent("Projects.json")) }

    private func makeFile(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func library(with files: [ProjectFile]) throws -> ProjectLibrary {
        struct Store: Encodable {
            let version = 1
            let projects: [Project]
            let folders: [ProjectFolder] = []
            let files: [ProjectFile]
        }
        let projects = Set(files.map(\.projectID)).map { Project(id: $0, name: $0.uuidString) }
        let store = Store(projects: projects, files: files)
        try JSONEncoder().encode(store).write(to: dir.appendingPathComponent("Projects.json"))
        return library()
    }

    @Test(arguments: [2_000, 4_000])
    func bulkRefreshReadsEachFileIDOnceAndLeavesUnchangedFilesAlone(_ count: Int) throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = UUID(), project = UUID()
        let unrelated = (0..<count).map { ProjectFile(projectID: other, path: "/other/\($0)") }
        let target = (0..<count).map { ProjectFile(projectID: project, path: "/target/\($0)", bookmark: Data([1])) }
        let lib = try library(with: unrelated + target)
        let results = target.map { ($0.id, ProjectLibrary.Lookup.found(path: $0.path, refreshedBookmark: $0.bookmark)) }
        try FileManager.default.removeItem(at: lib.storeURL)
        withObservationTracking {
            _ = lib.files
            _ = lib.missing
        } onChange: { Issue.record("An unchanged refresh notified the gallery") }
        var reads = 0
        lib.apply(results) { file in
            reads += 1
            return file.id
        }
        #expect(reads == 2 * count, "\(reads) file ID reads for \(count) results")
        #expect(!FileManager.default.fileExists(atPath: lib.storeURL.path))
    }

    @Test func refreshSkipsRemovedFilesAndUsesTheFirstDuplicateID() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = ProjectFile(projectID: UUID(), path: "/first")
        var duplicate = first
        duplicate.path = "/second"
        let removed = ProjectFile(projectID: first.projectID, path: "/removed")
        let lib = try library(with: [first, duplicate, removed])
        lib.removeFile(removed.id)
        lib.apply([(removed.id, .missing), (first.id, .found(path: "/moved", refreshedBookmark: Data([2])))])
        #expect(lib.missing.isEmpty)
        #expect(library().files.map(\.path) == ["/moved", "/second"])
        #expect(lib.files.first?.bookmark == Data([2]))
        var reads = 0
        lib.apply([(first.id, .missing)]) { file in
            reads += 1
            return file.id
        }
        #expect(reads == 1)
        #expect(lib.missing == [first.id])
    }

    @Test func projectsAndFoldersPersistRenameAndStayUnique() throws {
        let lib = library()
        let a = lib.createProject(named: "  Client  ")
        let b = lib.createProject(named: "client")
        #expect(a.name == "Client" && b.name == "client 2")   // Finder-style unique names
        let root = ProjectLocation(projectID: a.id, folderID: nil)
        let drafts = try #require(lib.createFolder(named: "Drafts", in: root))
        let inner = try #require(lib.createFolder(named: "Round 1", in: ProjectLocation(projectID: a.id, folderID: drafts.id)))
        #expect(lib.createFolder(named: "Drafts", in: root)?.name == "Drafts 2")
        lib.renameProject(a.id, to: "   ")
        #expect(lib.project(a.id)?.name == "Client")   // empty names are refused
        lib.renameFolder(inner.id, to: "First Round")
        let doc = try makeFile("cover.png")
        lib.add([doc], to: ProjectLocation(projectID: a.id, folderID: inner.id))

        let reloaded = library()
        #expect(reloaded.projects.map(\.name).sorted() == ["Client", "client 2"])
        #expect(reloaded.ancestry(of: inner.id).map(\.name) == ["Drafts", "First Round"])
        #expect(reloaded.files(in: ProjectLocation(projectID: a.id, folderID: inner.id)).map(\.name) == ["cover"])
        #expect(reloaded.fileCount(project: a.id) == 1)
        #expect(reloaded.folderTree(project: a.id).map(\.folder.name) == ["Drafts", "First Round", "Drafts 2"])
    }

    @Test func movesKeepTheTreeValid() throws {
        let lib = library()
        let p = lib.createProject(named: "P"), q = lib.createProject(named: "Q")
        let root = ProjectLocation(projectID: p.id, folderID: nil)
        let outer = try #require(lib.createFolder(named: "Outer", in: root))
        let inner = try #require(lib.createFolder(named: "Inner", in: ProjectLocation(projectID: p.id, folderID: outer.id)))
        // A folder can't go inside itself or its own subfolder.
        #expect(!lib.moveFolder(outer.id, to: ProjectLocation(projectID: p.id, folderID: inner.id)))
        #expect(!lib.moveFolder(outer.id, to: ProjectLocation(projectID: p.id, folderID: outer.id)))
        // A document moves between folders and is never duplicated within a project.
        let doc = try makeFile("a.jpg")
        let f = try #require(lib.add([doc], to: root).first)
        #expect(lib.moveFile(f.id, to: ProjectLocation(projectID: p.id, folderID: inner.id)))
        lib.add([doc], to: root)   // adding it again moves it back instead of adding a copy
        #expect(lib.fileCount(project: p.id) == 1)
        #expect(lib.files(in: root).count == 1)
        #expect(lib.moveFile(f.id, to: ProjectLocation(projectID: p.id, folderID: inner.id)))
        // Moving a folder to another project carries its folders and documents along.
        #expect(lib.moveFolder(outer.id, to: ProjectLocation(projectID: q.id, folderID: nil)))
        #expect(lib.folder(inner.id)?.projectID == q.id)
        #expect(lib.file(f.id)?.projectID == q.id)
        #expect(lib.fileCount(project: p.id) == 0)
        // Deleting a folder removes everything inside it; deleting a project removes its folders.
        lib.deleteFolder(outer.id)
        #expect(lib.folder(inner.id) == nil && lib.file(f.id) == nil)
        lib.createFolder(named: "Keep", in: ProjectLocation(projectID: q.id, folderID: nil))
        lib.deleteProject(q.id)
        #expect(lib.folders.allSatisfy { $0.projectID != q.id })
        #expect(FileManager.default.fileExists(atPath: doc.path))   // never touches the file on disk
    }

    @Test func movingAFolderMergesDocumentsAtTheirNestedDestinations() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library()
        let a = ProjectLocation(projectID: lib.createProject(named: "A").id)
        let b = ProjectLocation(projectID: lib.createProject(named: "B").id)
        let c = ProjectLocation(projectID: lib.createProject(named: "C").id)
        let outer = try #require(lib.createFolder(named: "Outer", in: a))
        let parent = ProjectLocation(projectID: a.projectID, folderID: outer.id)
        let inner = try #require(lib.createFolder(named: "Inner", in: parent))
        let doc = try makeFile("cover.chroma")
        let absent = dir.appendingPathComponent("missing.psd")
        let source = lib.add([doc, absent], to: ProjectLocation(projectID: a.projectID, folderID: inner.id))
        let existing = lib.add([doc, absent], to: b)
        let independent = try #require(lib.add([doc], to: c).first)

        #expect(lib.accept([.folder(outer.id)], at: b))
        let nested = ProjectLocation(projectID: b.projectID, folderID: inner.id)
        #expect(lib.fileCount(project: a.projectID) == 0)
        #expect(lib.fileCount(project: b.projectID) == 2)
        #expect(lib.files(in: b).isEmpty)
        #expect(lib.files(in: nested).map(\.id) == existing.map(\.id))
        let missing = try #require(existing.first { $0.name == "missing" })
        #expect(lib.missing == [missing.id])
        #expect(source.allSatisfy { lib.file($0.id) == nil })

        let reloaded = library()
        #expect(reloaded.fileCount(project: b.projectID) == 2)
        #expect(reloaded.files(in: nested).map(\.id) == existing.map(\.id))
        #expect(reloaded.files(in: c).map(\.id) == [independent.id])
        let archive = try #require(reloaded.createFolder(named: "Archive", in: b))
        #expect(reloaded.moveFolder(outer.id, to: ProjectLocation(projectID: b.projectID, folderID: archive.id)))
        #expect(reloaded.ancestry(of: inner.id).map(\.id) == [archive.id, outer.id, inner.id])
        #expect(reloaded.files(in: nested).map(\.id) == existing.map(\.id))

        // Moving the file alone uses the same rule, even when the destination row comes first.
        #expect(reloaded.moveFile(independent.id, to: b))
        #expect(reloaded.files(in: c).isEmpty)
        #expect(reloaded.files(in: b).first?.id == existing.first?.id)
        #expect(reloaded.fileCount(project: b.projectID) == 2)
        #expect(try Data(contentsOf: doc) == Data("x".utf8))
    }

    @Test func movingIntoAnOlderLibraryMergesOnlyTheMatchingRows() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = ProjectFile(projectID: UUID(), path: "/cover.psd")
        let first = ProjectFile(projectID: UUID(), path: source.path)
        let duplicate = ProjectFile(projectID: first.projectID, path: source.path)
        let unrelated = ProjectFile(id: source.id, projectID: UUID(), path: "/other.psd")
        let lib = try library(with: [source, first, duplicate, unrelated])
        #expect(lib.moveFile(source.id, to: ProjectLocation(projectID: first.projectID)))
        let reloaded = library()
        #expect(reloaded.files.map(\.id) == [first.id, unrelated.id])
        #expect(reloaded.file(unrelated.id)?.path == unrelated.path)
    }

    @Test(arguments: [false, true])
    func locateMergesAnExistingDocumentIntoTheMissingFilesFolder(wasMissing: Bool) throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library()
        let root = ProjectLocation(projectID: lib.createProject().id)
        let folder = try #require(lib.createFolder(in: root))
        let here = ProjectLocation(projectID: root.projectID, folderID: folder.id)
        let lost = try #require(lib.add([dir.appendingPathComponent("lost.psd")], to: here).first)
        let replacement = dir.appendingPathComponent("replacement.psd")
        if !wasMissing { _ = try makeFile("replacement.psd") }
        let existing = try #require(lib.add([replacement], to: root).first)
        #expect(lib.missing.contains(lost.id))
        #expect(lib.missing.contains(existing.id) == wasMissing)

        if wasMissing { _ = try makeFile("replacement.psd") }
        lib.relocate(lost.id, to: replacement)
        #expect(lib.missing.isEmpty)
        #expect(lib.files(in: root).isEmpty)
        #expect(lib.files(in: here).map(\.id) == [existing.id])
        let reloaded = library()
        #expect(reloaded.fileCount(project: root.projectID) == 1)
        #expect(reloaded.files(in: here).map(\.path) == [replacement.standardizedFileURL.path])
        #expect(reloaded.file(existing.id)?.bookmark != nil)
        #expect(reloaded.resolve(existing.id)?.standardizedFileURL.path == replacement.standardizedFileURL.path)
        #expect(try Data(contentsOf: replacement) == Data("x".utf8))
    }

    @Test(arguments: [false, true], [false, true])
    func refreshCannotUndoLocateOrANewerRefresh(staleFound: Bool, useLocate: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library()
        let root = ProjectLocation(projectID: lib.createProject().id)
        let original = try makeFile("original.png")
        let replacement = try makeFile("located.png")
        let file = try #require(lib.add([original], to: root).first)
        let initialPath = file.path, initialBookmark = file.bookmark
        // Suspend the lookup without occupying the worker that a newer refresh may need.
        let ready = AsyncStream<Void>.makeStream(), resume = AsyncStream<Void>.makeStream()
        let first = Task {
            defer { ready.continuation.finish() }
            await lib.refresh(project: root.projectID) { path, bookmark in
                #expect(path == initialPath && bookmark == initialBookmark)
                ready.continuation.yield(())
                var gate = resume.stream.makeAsyncIterator()
                _ = await gate.next()
                return staleFound ? .found(path: "/older.png", refreshedBookmark: Data([1])) : .missing
            }
        }
        var started = ready.stream.makeAsyncIterator()
        try #require(await started.next() != nil)
        if useLocate {
            lib.relocate(file.id, to: replacement)
        } else {
            await lib.refresh(project: root.projectID)
        }
        let current = lib.file(file.id)
        resume.continuation.finish()
        await first.value
        #expect(!lib.missing.contains(file.id))
        #expect(current?.path == (useLocate ? replacement : original).standardizedFileURL.path)
        #expect(lib.file(file.id) == current)
        #expect(library().file(file.id) == current)
    }

    @Test func movedDocumentsResolveAndMissingOnesAreFlagged() async throws {
        let lib = library()
        let p = lib.createProject(named: "P")
        let root = ProjectLocation(projectID: p.id, folderID: nil)
        let original = try makeFile("layout.png")
        let f = try #require(lib.add([original], to: root).first)
        #expect(f.bookmark != nil)

        // Renamed and moved in Finder: the bookmark follows it and the stored path updates.
        let sub = dir.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let moved = sub.appendingPathComponent("layout final.png")
        try FileManager.default.moveItem(at: original, to: moved)
        await lib.refresh(project: p.id)
        #expect(!lib.missing.contains(f.id))
        #expect(lib.file(f.id)?.path == moved.standardizedFileURL.path)
        #expect(library().file(f.id)?.path == moved.standardizedFileURL.path)   // persisted

        // Deleted: flagged missing, not removed; Locate… points it at a replacement.
        try FileManager.default.removeItem(at: moved)
        #expect(lib.resolve(f.id) == nil)
        #expect(lib.missing.contains(f.id))
        #expect(lib.file(f.id) != nil)
        let replacement = try makeFile("layout v2.png")
        lib.relocate(f.id, to: replacement)
        #expect(!lib.missing.contains(f.id))
        #expect(lib.resolve(f.id)?.standardizedFileURL.path == replacement.standardizedFileURL.path)

        // A reference with no bookmark falls back to its path.
        #expect(ProjectLibrary.locate(path: replacement.path, bookmark: nil) != .missing)
        #expect(ProjectLibrary.locate(path: dir.appendingPathComponent("nope.png").path, bookmark: nil) == .missing)
    }

    @Test func dragPayloadsRoundTripAndDropsAddOrMove() throws {
        let id = UUID()
        for item in [StartDragItem.recent(URL(fileURLWithPath: "/tmp/a b/c.png")), .file(id), .folder(id)] {
            #expect(StartDragItem(payload: item.payload) == item)
        }
        #expect(StartDragItem(payload: "hello") == nil)
        #expect(StartDragItem(payload: "chroma.start/file/not-a-uuid") == nil)

        let lib = library()
        let p = lib.createProject(named: "P")
        let folder = try #require(lib.createFolder(named: "F", in: ProjectLocation(projectID: p.id, folderID: nil)))
        let here = ProjectLocation(projectID: p.id, folderID: folder.id)
        let recent = try makeFile("recent.png"), finder = try makeFile("finder.tif")
        #expect(lib.accept([.recent(recent)], urls: [finder], at: here))
        #expect(lib.files(in: here).map(\.name) == ["finder", "recent"])
        let f = try #require(lib.files(in: here).first)
        #expect(lib.accept([.file(f.id)], at: ProjectLocation(projectID: p.id, folderID: nil)))
        #expect(lib.files(in: here).count == 1)
        #expect(!lib.accept([.folder(folder.id)], at: here))   // into itself: refused
    }

    @Test func failedRecoveryKeepsTheOriginalAfterEdits() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = dir.appendingPathComponent("Projects.json")
        let original = Data("{ damaged".utf8)
        try original.write(to: store)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let lib = library()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let problem = try #require(lib.storageProblem)
        #expect(problem.contains("couldn't set aside"))
        #expect(problem.contains("won't be saved"))
        lib.createProject()
        #expect(try Data(contentsOf: store) == original)
        #expect(lib.storageProblem == problem)
        #expect(library().projects.isEmpty)
    }

    @Test func readFailureIsDifferentFromFirstLaunch() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = library()
        #expect(empty.storageProblem == nil)
        let original = empty.createProject(named: "Original")
        let store = empty.storeURL
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.path)
        let lib = library()
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path)
        #expect(lib.storageProblem?.contains("won't be saved") == true)
        lib.createProject()
        #expect(library().projects == [original])
    }

    @Test func unreadableStoreIsSetAsideNotOverwritten() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = dir.appendingPathComponent("Projects.json")
        let older = Data("earlier recovery".utf8), damaged = Data("{ not json".utf8)
        let now = Int(Date().timeIntervalSince1970)
        let occupied = (now...now + 2).map { dir.appendingPathComponent("Projects.unreadable-\($0).json") }
        for path in occupied { try older.write(to: path) }
        try damaged.write(to: store)
        let lib = library()
        #expect(lib.projects.isEmpty)
        let project = lib.createProject(named: "Fresh")
        #expect(library().projects == [project])
        let earlierNames = Set(occupied.map(\.lastPathComponent))
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("unreadable") && !earlierNames.contains($0.lastPathComponent) }
        #expect(kept.count == 1)
        let backup = try #require(kept.first)
        #expect(lib.storageProblem == "Chroma couldn't read your projects, so it set the file aside as “\(backup.lastPathComponent)”.")
        #expect(try Data(contentsOf: backup) == damaged)
        for path in occupied { #expect(try Data(contentsOf: path) == older) }
    }
}

private extension Data {
    var utf8String: String { String(decoding: self, as: UTF8.self) }
}
