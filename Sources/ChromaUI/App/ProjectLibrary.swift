// Start window ▸ Projects: named collections of documents, organized in nested folders. App-wide, stored as
// JSON in Application Support. Files are kept as bookmarks (plus their last known path), so a document that is
// renamed or moved in Finder still opens; one that can't be found is shown as missing and can be located again
// or removed. Removing anything here never touches the files on disk.
import Foundation
import Observation

/// A named collection of documents.
struct Project: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var created = Date()
}

/// A folder inside a project. `parentID == nil` means it sits at the project's top level.
struct ProjectFolder: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var projectID: UUID
    var parentID: UUID?
    var name: String
}

/// A document reference inside a project. `folderID == nil` means the project's top level.
struct ProjectFile: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var projectID: UUID
    var folderID: UUID?
    /// The last known location; refreshed whenever the bookmark resolves somewhere else.
    var path: String
    var bookmark: Data?
    var added = Date()

    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// A place in a project: its top level (`folderID == nil`) or one of its folders.
struct ProjectLocation: Hashable, Sendable {
    var projectID: UUID
    var folderID: UUID?
}

@Observable
@MainActor
final class ProjectLibrary {
    /// The app's library. Replaceable before the Start window is built (snapshot tests use a temporary store).
    static var shared = ProjectLibrary(storeURL: ProjectLibrary.defaultStoreURL)

    private(set) var projects: [Project] = []
    private(set) var folders: [ProjectFolder] = []
    private(set) var files: [ProjectFile] = []
    /// Files whose document couldn't be found at the last check.
    private(set) var missing: Set<UUID> = []
    /// Read, recovery and write errors shown on the Start window.
    private(set) var storageProblem: String?

    @ObservationIgnored let storeURL: URL
    @ObservationIgnored private var canSave = true
    /// Only outstanding lookups need a token. A newer check supersedes even a check of the same path.
    @ObservationIgnored private var pendingLookups: [UUID: UUID] = [:]

    /// Application Support/<bundle id>/Projects.json, so a private-ID build (probes, previews) keeps its own.
    static var defaultStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.bsuite.chroma", isDirectory: true)
            .appendingPathComponent("Projects.json")
    }

    /// Whether bookmarks need a security scope (only when the app runs in the App Sandbox).
    nonisolated static let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    init(storeURL: URL) {
        self.storeURL = storeURL
        load()
    }

    // MARK: Queries

    /// Projects by name (Finder order: numbers compare by value).
    var sortedProjects: [Project] { projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }
    func folder(_ id: UUID) -> ProjectFolder? { folders.first { $0.id == id } }
    func file(_ id: UUID) -> ProjectFile? { files.first { $0.id == id } }

    func subfolders(of loc: ProjectLocation) -> [ProjectFolder] {
        folders.filter { $0.projectID == loc.projectID && $0.parentID == loc.folderID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func files(in loc: ProjectLocation) -> [ProjectFile] {
        files.filter { $0.projectID == loc.projectID && $0.folderID == loc.folderID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Folders and files directly inside a location.
    func itemCount(in loc: ProjectLocation) -> Int { subfolders(of: loc).count + files(in: loc).count }

    /// Every document in a project, at any depth.
    func fileCount(project id: UUID) -> Int { files.count(where: { $0.projectID == id }) }

    /// The folders from the project's top level down to `folderID` (breadcrumbs). Empty at the top level.
    func ancestry(of folderID: UUID?) -> [ProjectFolder] {
        var chain: [ProjectFolder] = []
        var next = folderID
        var seen = Set<UUID>()
        while let id = next, let f = folder(id), seen.insert(id).inserted {
            chain.insert(f, at: 0)
            next = f.parentID
        }
        return chain
    }

    /// Every folder of a project as (folder, depth), depth-first in name order: for Move To menus.
    func folderTree(project id: UUID) -> [(folder: ProjectFolder, depth: Int)] {
        var out: [(ProjectFolder, Int)] = []
        func walk(_ parent: UUID?, _ depth: Int) {
            for f in subfolders(of: ProjectLocation(projectID: id, folderID: parent)) {
                out.append((f, depth))
                walk(f.id, depth + 1)
            }
        }
        walk(nil, 0)
        return out
    }

    /// Whether `folderID` is `ancestorID` or lies anywhere inside it.
    func isFolder(_ folderID: UUID?, inside ancestorID: UUID) -> Bool {
        ancestry(of: folderID).contains { $0.id == ancestorID }
    }

    // MARK: Projects

    @discardableResult
    func createProject(named name: String = "Untitled Project") -> Project {
        let p = Project(name: uniqueName(Self.clean(name, fallback: "Untitled Project"), among: projects.map(\.name)))
        projects.append(p)
        save()
        return p
    }

    func renameProject(_ id: UUID, to name: String) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        let others = projects.filter { $0.id != id }.map(\.name)
        projects[i].name = uniqueName(Self.clean(name, fallback: projects[i].name), among: others)
        save()
    }

    /// Removes the project, its folders and its file references (the files stay on disk).
    func deleteProject(_ id: UUID) {
        projects.removeAll { $0.id == id }
        folders.removeAll { $0.projectID == id }
        let gone = files.filter { $0.projectID == id }.map(\.id)
        files.removeAll { $0.projectID == id }
        missing.subtract(gone)
        save()
    }

    // MARK: Folders

    @discardableResult
    func createFolder(named name: String = "Untitled Folder", in loc: ProjectLocation) -> ProjectFolder? {
        guard project(loc.projectID) != nil else { return nil }
        if let parent = loc.folderID, folder(parent)?.projectID != loc.projectID { return nil }
        let siblings = subfolders(of: loc).map(\.name)
        let f = ProjectFolder(projectID: loc.projectID, parentID: loc.folderID,
                              name: uniqueName(Self.clean(name, fallback: "Untitled Folder"), among: siblings))
        folders.append(f)
        save()
        return f
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        let f = folders[i]
        let siblings = subfolders(of: ProjectLocation(projectID: f.projectID, folderID: f.parentID))
            .filter { $0.id != id }.map(\.name)
        folders[i].name = uniqueName(Self.clean(name, fallback: f.name), among: siblings)
        save()
    }

    /// Removes a folder with everything inside it (the files stay on disk).
    func deleteFolder(_ id: UUID) {
        let doomed = Set(folders.filter { isFolder($0.id, inside: id) }.map(\.id))
        folders.removeAll { doomed.contains($0.id) }
        let gone = files.filter { $0.folderID.map(doomed.contains) ?? false }.map(\.id)
        files.removeAll { $0.folderID.map(doomed.contains) ?? false }
        missing.subtract(gone)
        save()
    }

    /// Moves a folder (with its contents) to another place, in this project or another. Refuses to move a
    /// folder into itself or one of its own folders. Returns whether it moved.
    @discardableResult
    func moveFolder(_ id: UUID, to loc: ProjectLocation) -> Bool {
        guard let i = folders.firstIndex(where: { $0.id == id }), project(loc.projectID) != nil else { return false }
        if let target = loc.folderID {
            guard let t = folder(target), t.projectID == loc.projectID, !isFolder(target, inside: id) else { return false }
        }
        let f = folders[i]
        if f.projectID == loc.projectID && f.parentID == loc.folderID { return false }
        let siblings = subfolders(of: loc).map(\.name)
        if f.projectID != loc.projectID {
            // Everything inside goes along to the other project.
            let inside = Set(folders.filter { isFolder($0.id, inside: id) }.map(\.id))
            for j in folders.indices where inside.contains(folders[j].id) { folders[j].projectID = loc.projectID }
            let moving = files.indices.filter { files[$0].folderID.map(inside.contains) ?? false }
            transfer(moving, to: loc.projectID)
        }
        folders[i].projectID = loc.projectID
        folders[i].parentID = loc.folderID
        folders[i].name = uniqueName(f.name, among: siblings)
        save()
        return true
    }

    // MARK: Files

    /// Adds documents to a place. A document already in that project is moved there instead of duplicated.
    @discardableResult
    func add(_ urls: [URL], to loc: ProjectLocation) -> [ProjectFile] {
        guard project(loc.projectID) != nil else { return [] }
        if let folderID = loc.folderID, folder(folderID)?.projectID != loc.projectID { return [] }
        var out: [ProjectFile] = []
        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            if let existing = files.firstIndex(where: { $0.projectID == loc.projectID && $0.path == path }) {
                files[existing].folderID = loc.folderID
                out.append(files[existing])
                continue
            }
            let f = ProjectFile(projectID: loc.projectID, folderID: loc.folderID, path: path,
                                bookmark: Self.bookmark(for: url))
            files.append(f)
            if !FileManager.default.fileExists(atPath: path) { missing.insert(f.id) }
            out.append(f)
        }
        save()
        return out
    }

    /// Moves a document to another place (another project too). Returns whether it moved.
    @discardableResult
    func moveFile(_ id: UUID, to loc: ProjectLocation) -> Bool {
        guard let i = files.firstIndex(where: { $0.id == id }), project(loc.projectID) != nil else { return false }
        if let folderID = loc.folderID, folder(folderID)?.projectID != loc.projectID { return false }
        let f = files[i]
        if f.projectID == loc.projectID && f.folderID == loc.folderID { return false }
        files[i].folderID = loc.folderID
        if f.projectID != loc.projectID { transfer([i], to: loc.projectID) }
        save()
        return true
    }

    /// Removes a document from its project (the file stays on disk).
    func removeFile(_ id: UUID) {
        files.removeAll { $0.id == id }
        missing.remove(id)
        save()
    }

    /// Points a missing document at its new location (Locate…).
    func relocate(_ id: UUID, to url: URL) {
        guard let i = files.firstIndex(where: { $0.id == id }) else { return }
        transfer([i], to: files[i].projectID, locating: url)
        save()
    }

    /// Keep the destination project's reference at the incoming folder. Index the project once for an
    /// entire subtree, and defer removals until all indices have been used. Locate also refreshes the
    /// surviving reference's bookmark, even if the selected path was already in the project.
    private func transfer(_ indices: [Int], to projectID: UUID, locating url: URL? = nil) {
        guard !indices.isEmpty else { return }
        let locatedPath = url?.standardizedFileURL.path
        let paths = Set(indices.map { locatedPath ?? files[$0].path })
        var destinations: [String: Int] = [:]
        var discarded = Set<Int>()
        for (i, file) in files.enumerated() where file.projectID == projectID && paths.contains(file.path) {
            // An older library can already list this path twice. Keep its first reference.
            if destinations[file.path] == nil { destinations[file.path] = i }
            else { discarded.insert(i) }
        }
        for i in indices {
            let file = files[i]
            let path = locatedPath ?? file.path
            let target = destinations[path] ?? i
            if target != i {
                files[target].folderID = file.folderID
                discarded.insert(i)
            } else {
                files[i].projectID = projectID
                destinations[path] = i
            }
            if let url {
                pendingLookups[files[target].id] = nil
                files[target].path = path
                files[target].bookmark = Self.bookmark(for: url)
                missing.remove(files[target].id)
            }
        }
        if !discarded.isEmpty {
            // Remove by position because another project can contain a row with the same stored ID.
            var stillMissing = Set<UUID>()
            files = files.enumerated().compactMap { i, file in
                guard !discarded.contains(i) else { return nil }
                if missing.contains(file.id) { stillMissing.insert(file.id) }
                return file
            }
            if missing != stillMissing { missing = stillMissing }
        }
    }

    // MARK: Finding documents

    /// Where a document is now, following its bookmark if it was renamed or moved; nil (and marked missing) if
    /// it can't be found. Updates the stored path and bookmark when they changed.
    func resolve(_ id: UUID) -> URL? {
        guard let f = file(id) else { return nil }
        apply([(id, Self.locate(path: f.path, bookmark: f.bookmark))])
        return missing.contains(id) ? nil : file(id)?.url
    }

    /// Checks every document of a project off the main thread (bookmarks can touch the disk), then updates
    /// paths and the missing set.
    func refresh(project id: UUID, locate: @escaping @Sendable (String, Data?) async -> Lookup = ProjectLibrary.locate) async {
        let work = files.filter { $0.projectID == id }.map { ($0.id, $0.path, $0.bookmark) }
        guard !work.isEmpty else { return }
        let token = UUID()
        for (fileID, _, _) in work { pendingLookups[fileID] = token }
        let results = await Task.detached(priority: .utility) {
            var results: [(UUID, Lookup)] = []
            results.reserveCapacity(work.count)
            for (fileID, path, bookmark) in work {
                results.append((fileID, await locate(path, bookmark)))
            }
            return results
        }.value
        apply(results.filter { pendingLookups[$0.0] == token })
    }

    /// The result of looking for a document.
    enum Lookup: Sendable, Equatable {
        case found(path: String, refreshedBookmark: Data?)
        case missing
    }

    /// Follows the bookmark first (it survives renames and moves on the same volume), then the stored path.
    /// A document in the Trash counts as missing.
    nonisolated static func locate(path: String, bookmark: Data?) -> Lookup {
        let fm = FileManager.default
        func usable(_ p: String) -> Bool { fm.fileExists(atPath: p) && !p.contains("/.Trash/") }
        if let bookmark {
            var stale = false
            var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            if isSandboxed { options.insert(.withSecurityScope) }
            if let url = try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale) {
                let p = url.standardizedFileURL.path
                if usable(p) {
                    return .found(path: p, refreshedBookmark: stale || p != path ? Self.bookmark(for: url) : nil)
                }
            }
        }
        if usable(path) {
            return .found(path: path, refreshedBookmark: bookmark == nil ? Self.bookmark(for: URL(fileURLWithPath: path)) : nil)
        }
        return .missing
    }

    nonisolated static func bookmark(for url: URL) -> Data? {
        let options: URL.BookmarkCreationOptions = isSandboxed ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : []
        return try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func apply(_ results: [(UUID, Lookup)], fileID: (ProjectFile) -> UUID = \.id) {
        // Index the current library once, preserving firstIndex's choice for duplicate IDs.
        var indices: [UUID: Int] = [:]
        if results.count > 1 {
            indices.reserveCapacity(files.count)
            for (i, file) in files.enumerated() {
                let id = fileID(file)
                if indices[id] == nil { indices[id] = i }
            }
        }
        var changed = false
        for (id, lookup) in results {
            pendingLookups[id] = nil // Synchronous resolve also supersedes background work.
            let index = results.count == 1 ? files.firstIndex { fileID($0) == id } : indices[id]
            guard let i = index else { continue }
            switch lookup {
            case .found(let path, let refreshed):
                if missing.contains(id) { missing.remove(id) }
                if files[i].path != path { files[i].path = path; changed = true }
                if let refreshed, files[i].bookmark != refreshed { files[i].bookmark = refreshed; changed = true }
            case .missing:
                if !missing.contains(id) { missing.insert(id) }
            }
        }
        if changed { save() }
    }

    // MARK: Names

    private static func clean(_ name: String, fallback: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? fallback : String(n.prefix(120))
    }

    /// `name`, or "name 2", "name 3"… when a sibling already uses it (Finder's rule; case-insensitive).
    private func uniqueName(_ name: String, among names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)".lowercased()) { n += 1 }
        return "\(name) \(n)"
    }

    // MARK: Storage

    private struct Store: Codable {
        var version = 1
        var projects: [Project]
        var folders: [ProjectFolder]
        var files: [ProjectFile]
    }

    private func load() {
        let data: Data
        do {
            data = try Data(contentsOf: storeURL)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            canSave = false
            storageProblem = "Chroma couldn't read your projects. Project changes won't be saved this session. \(error.localizedDescription)"
            return
        }
        do {
            let store = try JSONDecoder().decode(Store.self, from: data)
            projects = store.projects
            let ids = Set(projects.map(\.id))
            folders = store.folders.filter { ids.contains($0.projectID) }
            let folderIDs = Set(folders.map(\.id))
            // Orphans (a folder or file whose parent is gone) come back at their project's top level.
            for i in folders.indices where folders[i].parentID.map({ !folderIDs.contains($0) }) ?? false { folders[i].parentID = nil }
            files = store.files.filter { ids.contains($0.projectID) }
            for i in files.indices where files[i].folderID.map({ !folderIDs.contains($0) }) ?? false { files[i].folderID = nil }
        } catch {
            // Keep the unreadable file for recovery rather than overwriting it on the next save.
            let aside = storeURL.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            do {
                try FileManager.default.moveItem(at: storeURL, to: aside)
                storageProblem = "Chroma couldn't read your projects, so it set the file aside as “\(aside.lastPathComponent)”."
            } catch {
                canSave = false
                storageProblem = "Chroma couldn't set aside the unreadable projects file. Project changes won't be saved this session. \(error.localizedDescription)"
            }
        }
    }

    private func save() {
        guard canSave else { return }
        let store = Store(projects: projects, folders: folders, files: files)
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(store).write(to: storeURL, options: .atomic)
        } catch {
            storageProblem = "Chroma couldn't save your projects: \(error.localizedDescription)"
        }
    }
}

// MARK: - Drag and drop

/// Something dragged within the Start window: a recent document, a project's document or a folder. Carried as a
/// plain string so dropping it outside Chroma can never move a real file.
nonisolated enum StartDragItem: Hashable, Sendable {
    case recent(URL)
    case file(UUID)
    case folder(UUID)

    private static let prefix = "chroma.start/"

    var payload: String {
        switch self {
        case .recent(let url): Self.prefix + "recent/" + url.path
        case .file(let id): Self.prefix + "file/" + id.uuidString
        case .folder(let id): Self.prefix + "folder/" + id.uuidString
        }
    }

    init?(payload: String) {
        guard payload.hasPrefix(Self.prefix) else { return nil }
        let rest = payload.dropFirst(Self.prefix.count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let kind = rest[..<slash], value = String(rest[rest.index(after: slash)...])
        switch kind {
        case "recent" where value.hasPrefix("/"): self = .recent(URL(fileURLWithPath: value))
        case "file": guard let id = UUID(uuidString: value) else { return nil }; self = .file(id)
        case "folder": guard let id = UUID(uuidString: value) else { return nil }; self = .folder(id)
        default: return nil
        }
    }
}

extension ProjectLibrary {
    /// Drops onto a project, folder or breadcrumb: documents (from Finder or Recent) are added, a project's
    /// documents and folders are moved. Returns whether anything changed.
    @discardableResult
    func accept(_ items: [StartDragItem], urls: [URL] = [], at loc: ProjectLocation) -> Bool {
        var changed = false
        let added = urls + items.compactMap { if case .recent(let u) = $0 { u } else { nil } }
        if !added.isEmpty { changed = !add(added, to: loc).isEmpty || changed }
        for item in items {
            switch item {
            case .recent: break
            case .file(let id): changed = moveFile(id, to: loc) || changed
            case .folder(let id): changed = moveFolder(id, to: loc) || changed
            }
        }
        return changed
    }
}
