// What a profile picker lists: catalog options grouped into sections, each row with its gate verdict. Kept out of
// the view so tests can check every row against the engine.
import ChromaCore
import Foundation
import PrismColorCatalog
import PrismColorCore

struct ProfileRow: Identifiable, Equatable {
    let id: String
    let name: String
    /// A few muted words after the name: who publishes the file, or the remembered file's name.
    let source: String?
    let verdict: ProfileVerdict
    let isCurrent: Bool
    /// Locate Profile… (or a choice among several files) is offered.
    let recovery: Recovery
    /// Words the search matches besides the name (section, printing condition, publisher).
    let keywords: String

    enum Recovery: Equatable {
        case none, locate
        case choose([URL])
    }

    var isEnabled: Bool { verdict.isAllowed }
}

struct ProfileSection: Identifiable, Equatable {
    let id: String
    let title: String
    var rows: [ProfileRow]
}

struct ProfileListModel: Equatable {
    var sections: [ProfileSection]

    var rows: [ProfileRow] { sections.flatMap(\.rows) }

    /// Lists the options of `models` in picker sections, each row gated for `action` on `subject`.
    init(options: [ProfileOption], models: [ProfileColorModel], action: ProfileAction, subject: ProfileSubject) {
        var sections: [ProfileSection] = []
        func add(_ id: String, _ title: String, _ row: ProfileRow) {
            if let i = sections.firstIndex(where: { $0.id == id }) { sections[i].rows.append(row) }
            else { sections.append(ProfileSection(id: id, title: title, rows: [row])) }
        }
        // A press profile that only other software installs is listed once this Mac has it, or when Color Settings
        // remembers a file for it that is gone. Load Profile File… reads any other.
        func isHidden(_ option: ProfileOption) -> Bool {
            guard case .installedOnly? = option.entry?.provenance, case .locateFile = option.recovery else { return false }
            return option.rememberedFileProblem == nil
        }
        let marksCurrent = if case .create = action { false } else { true }
        for model in models {
            for option in options where option.model == model && !isHidden(option) {
                let (id, title) = Self.section(option, showModel: models.count > 1)
                let verdict = ProfileGate.decide(option, action: action, subject: subject)
                let recovery: ProfileRow.Recovery = switch option.recovery {
                case .locateFile: .locate
                case .chooseFile(let urls): .choose(urls)
                case .none: .none
                }
                let row = ProfileRow(id: option.id, name: option.name, source: Self.source(option), verdict: verdict,
                                     isCurrent: marksCurrent && ProfileGate.isCurrent(option, subject: subject),
                                     recovery: recovery,
                                     keywords: [title, option.printingCondition, Self.source(option)].compactMap { $0 }.joined(separator: " "))
                add(id, title, row)
            }
        }
        // Within a printing condition, the profiles this Mac has come first.
        for i in sections.indices where sections[i].id.hasPrefix("cmyk.") {
            sections[i].rows = sections[i].rows.filter(\.isEnabled) + sections[i].rows.filter { !$0.isEnabled }
        }
        // A printing condition with one profile joins Other Presses, so the list isn't a heading per row.
        let known = ["FOGRA39", "FOGRA45", "FOGRA47", "IFRA26", "FOGRA27", "FOGRA28", "FOGRA29", "SWOP", "CGATS TR006", "CGATS TR003", "CGATS TR005",
                     "CGATS TR002", "JCS2011"].map { "cmyk." + $0 }
        var other: ProfileSection?
        sections = sections.compactMap { section in
            guard section.id.hasPrefix("cmyk."), section.id != "cmyk.system", section.rows.count == 1,
                  !known.contains(section.id) else { return section }
            let title = (models.count > 1 ? "CMYK · " : "") + "Other Presses"
            if other == nil { other = ProfileSection(id: "cmyk.zother", title: title, rows: []) }
            other?.rows += section.rows
            return nil
        }
        if let other { sections.append(other) }
        // Press sections in a stable order: macOS first, then by title, then Other Presses.
        // Within each model, sections with a usable profile come first (at 32 bits, Linear Light leads).
        func modelRank(_ s: ProfileSection) -> Int {
            models.firstIndex { s.id.hasPrefix($0.rawValue + ".") || s.id.hasPrefix("file." + $0.rawValue) } ?? models.count
        }
        let order = sections.enumerated().sorted { a, b in
            let ra = modelRank(a.element), rb = modelRank(b.element)
            if ra != rb { return ra < rb }
            let ua = a.element.rows.contains(where: \.isEnabled), ub = b.element.rows.contains(where: \.isEnabled)
            if ua != ub { return ua }
            return Self.sortKey(a.element, a.offset) < Self.sortKey(b.element, b.offset)
        }
        self.sections = order.map(\.element)
    }

    private init(sections: [ProfileSection]) { self.sections = sections }

    /// Rows whose name or keywords contain every word of `query` (case- and accent-insensitive).
    func filtered(_ query: String) -> ProfileListModel {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return self }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return ProfileListModel(sections: sections.compactMap { section in
            var s = section
            s.rows = section.rows.filter { row in
                words.allSatisfy { row.name.range(of: $0, options: options) != nil || row.keywords.range(of: $0, options: options) != nil }
            }
            return s.rows.isEmpty ? nil : s
        })
    }

    // MARK: Grouping

    private static func sortKey(_ s: ProfileSection, _ offset: Int) -> String {
        // Keep catalog order except within press conditions, which sort by title after macOS's own.
        if s.id.hasPrefix("file.") { return "2000" }
        guard s.id.hasPrefix("cmyk.") else { return String(format: "%04d", offset) }
        if s.id == "cmyk.system" { return "1000" }
        if s.id == "cmyk.zother" { return "1999" }
        return "1001" + s.title
    }

    static func section(_ option: ProfileOption, showModel: Bool) -> (id: String, title: String) {
        let id = option.id
        guard option.isCatalogEntry else { return ("file." + option.model.rawValue, (showModel ? option.model.rawValue.uppercased() + " · " : "") + "Other Files") }
        let prefix = showModel ? (option.model == .rgb ? "RGB · " : option.model == .gray ? "Gray · " : "CMYK · ") : ""
        switch option.model {
        case .rgb:
            if id.hasSuffix(".linear") { return ("rgb.linear", prefix + "Linear Light (for 32 bits)") }
            if id.hasPrefix("video.") { return ("rgb.hdr", prefix + "HDR and Log Video") }
            let video = ["rgb.p3-", "rgb.bt", "rgb.2020-", "rgb.601-", "rgb.709-", "rgb.pal-"]
            if video.contains(where: id.hasPrefix) { return ("rgb.video", prefix + "Video and Cinema") }
            return ("rgb.working", prefix + "Photography and Design")
        case .gray:
            if id.hasSuffix(".linear") { return ("gray.linear", prefix + "Linear Light") }
            if id.hasPrefix("gray.gain-") { return ("gray.gain", prefix + "Dot Gain (Print)") }
            return ("gray.working", prefix + "Gray Gamma")
        case .cmyk:
            guard let condition = option.printingCondition else { return ("cmyk.system", prefix + "Built into macOS") }
            return ("cmyk." + condition, prefix + pressTitle(condition))
        default:
            return ("other", prefix + "Other")
        }
    }

    /// Printing conditions in plain words, with the standard's name kept for search.
    static func pressTitle(_ condition: String) -> String {
        switch condition {
        case "FOGRA39": "Coated Offset, Europe (FOGRA39)"
        case "FOGRA27": "Coated Offset, Europe (FOGRA27)"
        case "FOGRA45": "Web Coated Offset, Europe (FOGRA45)"
        case "FOGRA47": "Uncoated Offset, Europe (FOGRA47)"
        case "IFRA26": "Newspaper, Europe (IFRA26)"
        case "FOGRA28": "Web Coated Offset, Europe (FOGRA28)"
        case "FOGRA29": "Uncoated Offset, Europe (FOGRA29)"
        case "SWOP": "Web Coated, US (SWOP)"
        case "CGATS TR006": "Sheetfed Coated, US (GRACoL 2006)"
        case "CGATS TR003": "Web Coated, US (SWOP 2006 No. 3)"
        case "CGATS TR005": "Web Coated, US (SWOP 2006 No. 5)"
        case "CGATS TR002": "Newsprint, US (SNAP 2007)"
        case "JCS2011": "Japan Color 2011"
        default: condition
        }
    }

    static func source(_ option: ProfileOption) -> String? {
        if option.included != nil { return "Included with Chroma" }
        if let file = option.file { return file.lastPathComponent }
        switch option.entry?.provenance {
        case .standardsBody(let publisher, _)?: return publisher.replacingOccurrences(of: " (ICC Registry)", with: "")
        default: return nil
        }
    }
}
