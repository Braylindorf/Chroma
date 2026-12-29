// File-menu flows: open, save, save as, export, close with unsaved changes. Writes run off the main thread on a
// value copy of the document so typing stays responsive.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import UniformTypeIdentifiers

/// Error and confirmation alerts (sheets on a window when there is one).
@MainActor
enum ShellAlerts {
    static func show(_ error: any Error, title: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = (error as? IOError)?.description ?? error.localizedDescription
        alert.addButton(withTitle: "OK")
        if let window, window.attachedSheet == nil { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Shows a question that holds up a save or a quit, where the person can reach it, and returns the answer.
    static func ask(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window, window.attachedSheet == nil else { return alert.runModal() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        return await alert.beginSheetModal(for: window)
    }
}

/// An alert in a window of its own that leaves the main thread free, for a question without a window to be a sheet on.
@MainActor
private final class StandaloneQuestion: NSObject {
    private let alert: NSAlert
    private let reply: (NSApplication.ModalResponse) -> Void

    init(_ alert: NSAlert, reply: @escaping (NSApplication.ModalResponse) -> Void) {
        self.alert = alert
        self.reply = reply
        super.init()
        for button in alert.buttons {
            button.target = self
            button.action = #selector(answer)
        }
        alert.layout()
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    /// An alert numbers its buttons with the responses they stand for.
    @objc private func answer(_ button: NSButton) { reply(NSApplication.ModalResponse(button.tag)) }

    func close() { alert.window.orderOut(nil) }
}

/// Windows showing each session (the close guard and save sheets need them).
@MainActor
final class SessionWindows {
    static let shared = SessionWindows()
    private var windows: [UUID: WeakWindow] = [:]
    private var guards: [ObjectIdentifier: WindowCloseGuard] = [:]
    private struct WeakWindow { weak var window: NSWindow? }

    private var observers: [ObjectIdentifier: [any NSObjectProtocol]] = [:]

    func register(_ window: NSWindow, for session: EditorSession) {
        windows[session.id] = WeakWindow(window: window)
        let key = ObjectIdentifier(window)
        if guards[key] == nil || window.delegate !== guards[key] {
            let g = WindowCloseGuard(window: window, session: session)
            guards[key] = g
        }
        if observers[key] == nil {
            let nc = NotificationCenter.default
            let sid = session.id
            observers[key] = [
                nc.addObserver(forName: NSWindow.didBecomeMainNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { if let s = AppModel.shared.session(sid) { AppModel.shared.activeSession = s } }
                },
                nc.addObserver(forName: NSWindow.didResignMainNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { if AppModel.shared.activeSession?.id == sid { AppModel.shared.activeSession = nil } }
                },
            ]
        }
        if window.isMainWindow { AppModel.shared.activeSession = session }
    }
    func unregister(_ window: NSWindow) {
        // The session can already have a newer window, so forget only this one and any that are gone.
        windows = windows.filter { $0.value.window != nil && $0.value.window !== window }
        let key = ObjectIdentifier(window)
        guards[key] = nil
        observers.removeValue(forKey: key)?.forEach { NotificationCenter.default.removeObserver($0) }
    }
    func window(for session: EditorSession) -> NSWindow? { windows[session.id]?.window }
    func contains(_ window: NSWindow) -> Bool { guards[ObjectIdentifier(window)] != nil }
    var documentWindows: [(EditorSession, NSWindow)] {
        AppModel.shared.sessions.compactMap { s in window(for: s).map { (s, $0) } }
    }
}

public enum SaveFormat: String, CaseIterable, Sendable {
    case chroma, psd, psb

    nonisolated var output: ExportFormat {
        switch self {
        case .chroma: .chroma
        case .psd: .psd
        case .psb: .psb
        }
    }
    var type: UTType {
        switch self {
        case .chroma: DocumentIO.chromaType
        case .psd: UTType(filenameExtension: "psd") ?? .data
        case .psb: DocumentIO.psbType
        }
    }
    var title: String { self == .chroma ? output.displayName : "\(output.displayName) Document" }
    init?(url: URL) { self.init(rawValue: url.pathExtension.lowercased()) }
}

/// A file waiting to be opened.
struct FileOpen {
    var url: URL
    var colors: OpeningColors
    /// Whether a file with several pages shows the page chooser, or opens its first picture.
    var asksForPages = true
}

@MainActor
public enum DocumentActions {
    // MARK: Open

    public static func showOpenPanel(_ app: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentIO.readableTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose images or Chroma documents to open."
        guard panel.runModal() == .OK else { return }
        open(panel.urls, app: app)
    }

    typealias ChooseRasterPages = (RasterPages, @escaping (RasterPageChoice?) -> Void) -> Void

    public static func open(_ urls: [URL], app: AppModel) {
        open(urls, app: app, choose: RasterPagesDialog.present)
    }

    static func open(_ urls: [URL], app: AppModel, choose: @escaping ChooseRasterPages) {
        let colors = app.openingColors
        app.pendingFileOpens += urls.map { FileOpen(url: $0, colors: colors) }
        openNextFile(app, choose: choose)
    }

    public static func open(_ url: URL, app: AppModel) {
        open([url], app: app)
    }

    /// Opens the first picture of each file without asking about its other pages.
    static func openFirstPictures(_ urls: [URL], app: AppModel) {
        let colors = app.openingColors
        app.pendingFileOpens += urls.map { FileOpen(url: $0, colors: colors, asksForPages: false) }
        openNextFile(app, choose: RasterPagesDialog.present)
    }

    /// The serial open queue owns one notice. A page chooser pauses the read and has its own feedback.
    static func withOpeningNotice<T>(_ url: URL, app: AppModel, read: () async throws -> T) async rethrows -> T {
        let notice = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(500))
            try Task.checkCancellation()
            app.openingMessage = "Opening “\(url.lastPathComponent)”…"
        }
        defer {
            notice.cancel()
            app.openingMessage = nil
        }
        return try await read()
    }

    private enum OpenResult {
        case opened(EditorSession)
        case choosePages(RasterPages)
    }

    static func pagesForOpen(_ target: DocumentFile, app: AppModel) async throws -> RasterPages? {
        do {
            return try await Task.detached(priority: .userInitiated) { try RasterPages.inspect(target.url) }.value
        } catch {
            // A file can move while its window is still open. The existing session needs no disk read.
            guard app.session(for: target) != nil else { throw error }
            return nil
        }
    }

    /// Opens the waiting files one at a time, in order, reading each away from the main thread.
    private static func openNextFile(_ app: AppModel, choose: @escaping ChooseRasterPages) {
        guard !app.isOpeningFile, !app.pendingFileOpens.isEmpty else { return }
        app.isOpeningFile = true
        let file = app.pendingFileOpens.removeFirst(), url = file.url
        Task { @MainActor in
            defer {
                app.isOpeningFile = false
                openNextFile(app, choose: choose)
            }
            do {
                let result: OpenResult = try await withOpeningNotice(url, app: app) {
                    let target = await DocumentFile.resolve(url)
                    // Different pages and the layer stack share a URL. Offer the choice before reusing a window.
                    if file.asksForPages, let inventory = try await pagesForOpen(target, app: app),
                       inventory.pages.count > 1 {
                        return .choosePages(inventory)
                    }
                    return .opened(try await app.openInBackground(target, colors: file.colors))
                }
                let session: EditorSession
                switch result {
                case .opened(let opened):
                    session = opened
                case .choosePages(let inventory):
                    let choice = await withCheckedContinuation { reply in
                        choose(inventory) { reply.resume(returning: $0) }
                    }
                    guard let choice else { return }
                    session = try await withOpeningNotice(url, app: app) {
                        try await app.open(inventory, choice: choice, colors: file.colors)
                    }
                }
                finishOpen(session, url: url, app: app)
            } catch {
                showOpenError(error, url: url, app: app, window: file.asksForPages ? nil : NSApp.keyWindow)
            }
        }
    }

    private static func finishOpen(_ session: EditorSession, url: URL, app: AppModel) {
        if app.recordsRecentDocuments { RecentDocuments.shared.add(url) }
        app.closeStartWindow?()
        session.showMessage("Opened “\(url.lastPathComponent)”")
    }

    private static func showOpenError(_ error: any Error, url: URL, app: AppModel, window: NSWindow?) {
        if app.recordsRecentDocuments { RecentDocuments.shared.removeIfMissing(url) }
        ShellAlerts.show(error, title: "Couldn't open “\(url.lastPathComponent)”", in: window)
    }

    // MARK: Save

    /// Where a save goes, and the file it may replace there: the one the window knows, or the one that was there when
    /// the person chose the place. It is fixed when they ask, so whatever happens after that can't change it.
    nonisolated private struct Destination: Sendable {
        let url: URL
        let file: FileRecord
        var key: SaveDestination? { file.place }
    }

    /// `inPlace` follows the window's own file to where it was moved. Otherwise a panel was accepted just now, and what
    /// is there has to be looked at before anything else can write there.
    private static func destination(for s: EditorSession, url: URL, resolved: Bool = false, inPlace: Bool) -> Task<Destination, Never> {
        guard inPlace else {
            let file = resolved ? nil : DocumentFile(url)
            let chosen = Destination(url: file?.url ?? url, file: file?.record ?? FileRecord(url))
            return Task { chosen }
        }
        if let pending = latestSave(of: s)?.value.save, pending.url == url { return pending.destination }
        let record = s.fileRecord
        return Task.detached(priority: .userInitiated) {
            let target = record?.moved(from: url) ?? url
            let found = FileRecord(target)
            return Destination(url: target, file: record?.moved(to: found.place) ?? found)
        }
    }

    private struct SaveSnapshot {
        var document: Document
        let entry: UUID
        let conversion: InkConversionSettings
        let source: ProtectedPSD?

        init(_ session: EditorSession) {
            session.endPendingToolEdits()
            document = session.committedDocument
            entry = session.history.current.id
            conversion = session.app.colorSettings.conversion
            source = session.protectedPSD
        }
    }

    private struct PendingSave {
        let url: URL
        let format: SaveFormat
        let destination: Task<Destination, Never>
    }

    private struct PendingWrite {
        let order: Int
        let session: EditorSession
        /// What the question about it says.
        let message: String, detail: String
        /// The servers its files are on. Nil stands for the local disks.
        let servers: Set<String?>
        /// It waits for an answer of its own, so another question would only be in the way.
        let isAsking: () -> Bool
        /// Lets go of the write at once. The file stays as it was, or is the complete new one.
        let stop: () -> Void
        let destinations: Task<[SaveDestination?], Never>
        /// Returns when the write ended or was stopped.
        let end: () async -> Void
        /// Returns the files it left, once it can't change any of the given destinations anymore.
        let finish: ([SaveDestination?]) async -> [FileRecord]
        var save: PendingSave?
        /// The files an export replaces, as they were when the person chose them.
        var exported: [(url: URL, file: FileRecord)] = []
        /// It was stopped while its writer replaced a file. Only later writes to that file still wait for it.
        var isStopped = false
    }
    /// Every save and export that can still change a file, whichever window or command asked for it.
    private static var writes: [UUID: PendingWrite] = [:]
    private static var writeCount = 0
    /// The writes that show a question about their own file.
    private static var asking: Set<UUID> = []

    /// Marks that a write asks about its own file, and makes room for that on its window.
    private static func beginAsking(_ id: UUID) {
        asking.insert(id)
        withdrawQuestion(id)
    }
    /// Whether documents of `app` still write, also ones whose window is closed.
    static func hasPendingWrites(in app: AppModel) -> Bool { writes.values.contains { $0.session.app === app && !$0.isStopped } }

    static func waitForWrites() async {
        while let pending = writes.values.first { _ = await pending.finish([nil]) }
    }

    private static func latestSave(of s: EditorSession) -> (key: UUID, value: PendingWrite)? {
        writes.filter { $1.session === s && $1.save != nil && !$1.isStopped }.max { $0.value.order < $1.value.order }
    }

    /// The last write that decides whether closing `s` loses anything: a save, or an export that replaces its file.
    private static func writeBeforeClosing(_ s: EditorSession) -> UUID? {
        writes.filter { _, write in
            !write.isStopped && (write.session === s && write.save != nil || write.exported.contains { url, file in
                s.app.owners(of: url, file: file, or: write.session).contains { $0 === s }
            })
        }.max { $0.value.order < $1.value.order }?.key
    }
    static func isWriting(_ s: EditorSession) -> Bool { writeBeforeClosing(s) != nil }

    /// Waits for every write of `app` in turn. After half a second it asks, because a server that stopped responding can hold
    /// one for good. False means the person cancelled what waits for it.
    static func finishWrites(in app: AppModel) async -> Bool {
        while let next = writes.filter({ $0.value.session.app === app && !$0.value.isStopped }).min(by: { $0.value.order < $1.value.order }) {
            guard await finishWrite(next.key) else { return false }
        }
        return true
    }

    /// The question belongs to `s`, or to the session that writes.
    private static func finishWrite(_ id: UUID, for s: EditorSession? = nil) async -> Bool {
        await sharedWait(id) {
            while let write = writes[id], !write.isStopped {
                switch await offerToStop(id, write.message, write.detail, in: s ?? write.session, waits: write.isAsking, end: write.end) {
                case .alertFirstButtonReturn: return false
                case .alertSecondButtonReturn:
                    write.stop()
                    await write.end()
                // It ended, or it has a question of its own and gets this one again after that.
                default: break
                }
            }
            return true
        }
    }

    /// Runs `write` once the earlier writes to any of its destinations have ended, whether or not they succeeded, then
    /// `settle` with what it returned. `write` gets the files that the earlier ones of `s` left, the latest last. The person
    /// who chose the file didn't know about a version that another window leaves there, and it can be that document's only
    /// copy. Two windows may name the same file, and Save As can change one window's target, so a session's save also follows
    /// its `previous` one. The order is fixed here, before the main actor yields. `claim` stops it, and `stopped` is its value
    /// then: nobody who waits for the write depends on the worker anymore. If that was replacing a file by then, it still
    /// can, so a later write to that file has to wait for the worker.
    ///
    /// `replaced` tells the windows about each file that took its place, so what counts as saved follows the disk and not
    /// how the write ended. `settle` returns whether the write failed.
    static func inOrder<Value: Sendable>(_ id: UUID = UUID(), for s: EditorSession, _ claim: WriteClaim, _ files: [URL], isExport: Bool,
                                         on servers: Set<String?>? = nil, to destinations: Task<[SaveDestination?], Never>,
                                         after previous: UUID? = nil, stopped: Value, write: @escaping ([FileRecord]) async -> Value,
                                         replaced: @escaping (WriteClaim.Change, _ isLate: Bool) -> Void,
                                         settle: @escaping (Value, [FileRecord]) -> Bool) -> Task<Value, Never> {
        // A server that doesn't answer can't tell where a file is, but no file there is on another volume.
        let servers = servers ?? Set(files.map { SaveDestination.server(of: $0) })
        let predecessors = writes.filter { $0.key == previous || !servers.isDisjoint(with: $0.value.servers) }
            .sorted { $0.value.order < $1.value.order }
        let work = Task { () -> Value in
            let mine = await destinations.value
            var left: [FileRecord] = []
            for (prior, pending) in predecessors {
                let theirs = await pending.destinations.value
                guard prior == previous || mayMeet(mine, theirs) else { continue }
                let files = await pending.finish(mine)
                if pending.session === s { left += files }
            }
            return claim.isStopped ? stopped : await write(left)
        }
        let (value, stopWork) = stoppable(work, stopped: stopped)
        // Looking up a place on a server can get stuck as well, and later writes there compare theirs with it.
        let (places, stopLookup) = stoppable(destinations, stopped: [])
        let task = Task { () -> (value: Value, left: [FileRecord], reserved: FileRecord?) in
            let value = await value.value
            let (changes, doubtful) = claim.takeChanges()
            if doubtful == nil { writes[id] = nil } else { writes[id]?.isStopped = true }
            // `settle` can have an error to show on the same window.
            withdrawQuestion(id)
            let left = changes.map { change in
                replaced(change, false)
                return change.written
            }
            if let doubtful {
                for window in s.app.owners(of: doubtful.url, file: doubtful.file, or: s) { window.markNeverSaved() }
            }
            if settle(value, left) { s.app.failedWrites += 1 }
            return (value, left, doubtful?.file)
        }
        // What a worker still did after it was stopped. Another program can have written there since.
        let late = Task { () -> [FileRecord] in
            guard await task.value.reserved != nil else { return [] }
            _ = await work.value
            var left: [FileRecord] = []
            for change in claim.takeChanges().done {
                if await Task.detached(operation: { change.written.isStill(at: change.url) }).value { replaced(change, true) }
                left.append(change.written)
            }
            writes[id] = nil
            return left
        }
        writeCount += 1
        writes[id] = PendingWrite(
            order: writeCount, session: s,
            message: (files.count == 1 ? "“\(files[0].lastPathComponent)” is" : "\(files.count) files are")
                + " still being \(isExport ? "exported" : "saved").",
            detail: "You can wait until it finishes. If you stop it, " + (isExport ? "" : "your changes stay unsaved, and ")
                + (files.count > 1 ? "files that aren't finished stay as they were, except one that is being replaced already."
                    : "the file stays as it was, unless it is being replaced already."),
            servers: servers, isAsking: { asking.contains(id) },
            stop: {
                claim.stop()
                stopWork()
                stopLookup()
            },
            destinations: places, end: { _ = await task.value }, finish: { theirs in
                let (_, left, reserved) = await task.value
                guard let reserved, mayMeet(theirs, [reserved.place]) else { return left }
                return left + (await late.value)
            })
        return Task { await task.value.value }
    }

    /// Whether two writes can reach the same file. A volume that can't be identified counts as any.
    private static func mayMeet(_ a: [SaveDestination?], _ b: [SaveDestination?]) -> Bool {
        a.contains(nil) || b.contains(nil) || !Set(a).isDisjoint(with: b)
    }

    /// `work`, or `stopped` as soon as `stop` is called.
    private static func stoppable<Value: Sendable>(_ work: Task<Value, Never>, stopped: Value) -> (value: Task<Value, Never>, stop: () -> Void) {
        let (values, value) = AsyncStream<Value>.makeStream()
        Task { value.yield(await work.value) }
        let first = Task {
            var values = values.makeAsyncIterator()
            return await values.next() ?? stopped
        }
        return (first, { value.yield(stopped) })
    }

    /// File ▸ Save. Documents from flat formats (or never saved) go through Save As.
    public static func save(_ s: EditorSession, completion: ((Bool) -> Void)? = nil) {
        save(s, confirm: PSDSaveWarning.present, completion: completion)
    }

    static func save(_ s: EditorSession, confirm: PSDSaveWarning.Confirm, completion: ((Bool) -> Void)?) {
        if let pending = latestSave(of: s)?.value.save {
            write(s, to: pending.url, format: pending.format, inPlace: true, confirm: confirm, completion: completion)
            return
        }
        guard s.canSaveInPlace, let url = s.fileURL, let format = SaveFormat(url: url) else {
            saveAs(s, completion: completion); return
        }
        write(s, to: url, format: format, inPlace: true, confirm: confirm, completion: completion)
    }

    /// `inPlace` is File ▸ Save: no panel asked about replacing what is there now.
    /// Ask once per kind of conversion while the document stays open. Discarding a mask or a path
    /// outright always needs approval for the current snapshot.
    static func write(_ s: EditorSession, to url: URL, format: SaveFormat, inPlace: Bool = false, confirm: PSDSaveWarning.Confirm,
                      retry: @escaping PSBRetry.Choose = PSBRetry.choose, completion: ((Bool) -> Void)?) {
        // Save uses the open file or pending destination. Save As resolves the panel choice at acceptance.
        do {
            try format.output.validateDestination(url)
        } catch {
            ShellAlerts.show(error, title: "Couldn't save “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
            completion?(false)
            return
        }
        let bound = destination(for: s, url: url, resolved: true, inPlace: inPlace)
        var snapshot = SaveSnapshot(s)
        func submit() {
            enqueueWrite(s, snapshot: snapshot, to: url, format: format, inPlace: inPlace, destination: bound, retry: retry, completion: completion)
        }
        guard format.output.isPSD else { submit(); return }
        PSDSaveWarning.approve(s, url: url, document: snapshot.document, confirm: confirm) { choice, document in
            switch choice {
            case .savePSD:
                snapshot.document = document
                submit()
            case .saveChroma: saveAs(s, format: .chroma, completion: completion)
            case .cancel: completion?(false)
            }
        }
    }

    /// File ▸ Save As offers Chroma, PSD and PSB.
    public static func saveAs(_ s: EditorSession, completion: ((Bool) -> Void)? = nil) {
        let initial = s.canSaveInPlace ? s.fileURL.flatMap(SaveFormat.init(url:)) : nil
        saveAs(s, format: initial ?? .chroma, completion: completion)
    }

    static func prepareSavePanel(_ panel: NSSavePanel, for s: EditorSession, format initial: SaveFormat) -> FormatPicker {
        // A crop already submitted with Return can change which formats fit.
        SelectionTools.finishSubmittedCrop(in: s)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        // The display name is the stem. It can itself end in a recognized extension.
        panel.nameFieldStringValue = s.displayName + "." + initial.rawValue
        if let dir = s.fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        if let omitted = s.omittedPSDData {
            panel.message = "Chroma couldn’t import \(omitted). Save a copy to keep the original file intact."
        }
        let picker = FormatPicker(panel: panel, selected: initial, document: s.committedDocument)
        panel.accessoryView = picker.view
        return picker
    }

    private static func saveAs(_ s: EditorSession, format initial: SaveFormat, completion: ((Bool) -> Void)?) {
        let panel = NSSavePanel()
        let picker = prepareSavePanel(panel, for: s, format: initial)

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url?.resolvingSymlinksInPath() else { completion?(false); return }
            panel.orderOut(nil) // The PSD warning can follow on the same window.
            write(s, to: url, format: picker.selected, confirm: PSDSaveWarning.present, completion: completion)
        }
        if let w = SessionWindows.shared.window(for: s), w.attachedSheet == nil { panel.beginSheetModal(for: w, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }

    /// Writes the committed document in the background, then marks the session saved.
    static func write(_ s: EditorSession, to url: URL, format: SaveFormat, inPlace: Bool = false,
                      writer: (@Sendable (Document, SaveFormat, URL) throws -> Void)? = nil,
                      completion: ((Bool) -> Void)?) {
        enqueueWrite(s, snapshot: SaveSnapshot(s), to: url, format: format, inPlace: inPlace,
                     destination: destination(for: s, url: url, inPlace: inPlace),
                     writer: writer, completion: completion)
    }

    private static func enqueueWrite(_ s: EditorSession, snapshot: SaveSnapshot, to url: URL, format: SaveFormat,
                                     inPlace: Bool = false, destination: Task<Destination, Never>,
                                     writer: (@Sendable (Document, SaveFormat, URL) throws -> Void)? = nil,
                                     retry: @escaping PSBRetry.Choose = PSBRetry.choose, completion: ((Bool) -> Void)?) {
        let byteLimit = DocumentIO.psdByteLimit
        let doc = snapshot.document, entry = snapshot.entry
        let labConversion = snapshot.conversion
        s.isSaving = true
        s.showMessage("Saving “\(url.lastPathComponent)”…")
        let id = UUID()
        let claim = WriteClaim()
        _ = inOrder(id, for: s, claim, [url], isExport: false, to: Task { [await destination.value.key] },
                           after: latestSave(of: s)?.key, stopped: SaveOutcome.cancelled, write: { left -> SaveOutcome in
            let place = await destination.value, target = place.url
            claim.allow(left.last { $0.place == place.key } ?? place.file, at: target)
            while !claim.isStopped {
                switch await approve(target, for: s, claim, id, source: snapshot.source, isSave: true, inPlace: inPlace) {
                case .replace: break
                case .saveAs: return .elsewhere
                case .cancel: return .cancelled
                }
                let outcome = await Task.detached(priority: .userInitiated) { () -> SaveOutcome in
                    do {
                        if let key = place.key, SaveDestination(target) != key {
                            throw IOError.writeFailed("the destination folder changed. Choose a new location with Save As.")
                        }
                        try DocumentIO.withFixedDestinations([target]) {
                            try DocumentIO.$replacementPolicy.withValue(claim) {
                                if let writer { try writer(doc, format, target) }
                                else {
                                    try DocumentIO.$psdByteLimit.withValue(byteLimit) {
                                        try writeSnapshot(doc, format, target, labConversion: labConversion)
                                    }
                                }
                            }
                        }
                        return .written
                    } catch { return .failed(error) }
                }.value
                if case .failed(IOError.destinationChanged) = outcome { continue }
                return outcome
            }
            return .cancelled
        }, replaced: { change, isLate in
            // A file belongs to one window. The person chose to replace it here, and nothing in the others is lost.
            for other in s.app.owners(of: change.url, file: change.replaced) where other !== s { other.loseFile() }
            // By then the window can have a file somewhere else.
            guard !isLate || s.fileURL == nil || s.app.owners(of: change.url, file: change.replaced).contains(where: { $0 === s }) else { return }
            s.markSaved(to: change.url, record: change.written.rememberingContents(at: change.url), at: entry, pixelAspectRatio: doc.pixelAspectRatio)
            RecentDocuments.shared.add(change.url)
        }, settle: { outcome, left in
            s.isSaving = latestSave(of: s) != nil
            guard left.isEmpty else {
                s.showMessage("Saved “\(url.lastPathComponent)”")
                completion?(true)
                return false
            }
            switch outcome {
            case .elsewhere:
                s.showMessage("“\(url.lastPathComponent)” wasn't saved")
                saveAs(s, format: format, completion: completion)
            case .written, .cancelled:
                s.showMessage("“\(url.lastPathComponent)” wasn't saved")
                completion?(false)
            case .failed(let limit as PSDSizeLimit) where format == .psd:
                s.showMessage("“\(url.lastPathComponent)” wasn't saved")
                // Publish the question before a waiting Close or Quit can resume. Accepting a
                // destination replaces the question with a queued write in the same actor turn.
                s.app.psbQuestions[id] = s.id
                retry(s, url, limit, false) { chosen in
                    s.app.psbQuestions[id] = nil
                    guard let chosen else { completion?(false); return }
                    let target = Task { Destination(url: chosen.url, file: chosen.record) }
                    enqueueWrite(s, snapshot: snapshot, to: chosen.url, format: .psb, destination: target, completion: completion)
                }
                return false
            case .failed(let error):
                s.showMessage("Couldn't save “\(url.lastPathComponent)”")
                ShellAlerts.show(error, title: "Couldn't save “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
                completion?(false)
                return true
            }
            return false
        })
        writes[id]?.save = PendingSave(url: url, format: format, destination: destination)
        // Save, chosen when closing, needs the same way out as a save that was already running.
        if let attempt = closeRequests[s.id]?.attempt {
            Task { if await !finishWrite(id) { settleClose(s, attempt, false) } }
        }
    }

    private enum SaveOutcome: Sendable {
        case written, failed(any Error)
        /// The person chose Save As or Cancel when asked about the file.
        case elsewhere, cancelled
    }

    /// Lets `claim` replace what is at `url` now, and asks first when that isn't what it was meant to replace. Only File ▸
    /// Save, `inPlace`, also asks about that same file when another window took it over: in a panel, the person chose it.
    private static func approve(_ url: URL, for s: EditorSession, _ claim: WriteClaim, _ id: UUID,
                                source: ProtectedPSD?, isSave: Bool, inPlace: Bool = false) async -> FileChangeWarning.Choice {
        guard let expected = claim.expected(at: url) else { return .cancel }
        let current = await prepare(url, for: s)
        let isTaken = inPlace && s.app.owners(of: url, file: current).contains { $0 !== s }
        let difference = isTaken ? .changed : await expected.difference(at: url, isApproval: !inPlace)
        // Check the actual replacement, including a PSB retry and exports under another spelling of the name.
        let omitted = source?.omissionsIfReplacing(url, file: current)
        guard difference != nil || omitted != nil else {
            claim.allow(expected.updated(to: current), at: url)
            return .replace
        }
        guard !claim.isStopped else { return .cancel }
        beginAsking(id)
        defer { asking.remove(id) }
        let choice = await FileChangeWarning.ask(s, about: url, difference, omitted: omitted, isSave: isSave)
        if choice == .replace { claim.allow(current, at: url) }
        return choice
    }

    /// Records what is at `url` before `s` replaces it. A window whose file was moved away from there gets the new name
    /// first, because what is written under the old one is another file.
    private static func prepare(_ url: URL, for s: EditorSession) async -> FileRecord {
        let file = await Task.detached(priority: .userInitiated) { FileRecord(url) }.value
        for owner in s.app.owners(of: url, file: file) {
            guard let record = owner.fileRecord, let old = owner.fileURL else { continue }
            let isOther = owner !== s
            let found = await Task.detached(priority: .userInitiated) { record.moved(from: old, evenIfReplaced: isOther).map { ($0, SaveDestination($0)) } }.value
            if let (new, place) = found, owner.fileURL == old { owner.setFile(new, record: owner.fileRecord?.moved(to: place)) }
        }
        return file
    }

    nonisolated private static func writeSnapshot(_ doc: Document, _ format: SaveFormat, _ url: URL,
                                                   labConversion: InkConversionSettings) throws {
        switch format {
        case .psd, .psb:
            var options = ExportOptions()
            options.labConversion = labConversion
            options.includeLocation = true
            try exportDocument(doc, format: format.output, options: options, to: url)
        case .chroma: try DocumentIO.writeNative(doc, workingPreview: styledNativePreview(doc), to: url)
        }
    }

    nonisolated private static func styledNativePreview(_ document: Document) throws -> PixelBuffer? {
        guard document.colorMode != .cmyk, document.allLayers.contains(where: {
            $0.isVisible && $0.kind != .adjustment && $0.style?.hasVisibleEffects == true
                && ($0.mask?.isEnabled == true || $0.vectorMask?.affectsCoverage == true)
        }) else { return nil }
        return try Compositor().workingThumbnail(document, maxDimension: 256)
    }

    // MARK: Export

    /// File ▸ Export ▸ Quick Export as PNG.
    public static func quickExportPNG(_ s: EditorSession) {
        quickExport(s, format: .png)
    }

    static func quickExport(_ s: EditorSession, format: ExportFormat) {
        if let reason = format.unavailableReason(in: s.menuFacts.colorMode) {
            s.showMessage(reason)
            return
        }
        let panel = NSSavePanel()
        if let type = format.panelType { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = s.displayName + "." + format.fileExtension
        let run: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
            s.endPendingToolEdits()
            let doc = s.committedDocument
            var sharing = ExportOptions()
            sharing.sixteenBit = doc.exact16BitEditingUnavailableReason != nil
            s.app.preferences.share(in: &sharing)
            let file = FileRecord(url)
            exportCopy(from: s, document: doc, to: url, replacing: file, format: format, options: sharing) { url, result in
                switch result {
                case .success: s.showMessage("Exported “\(url.lastPathComponent)”")
                case .failure(is WriteCancelled): s.showMessage("“\(url.lastPathComponent)” wasn't exported")
                case .failure(let error):
                    s.showMessage("Couldn't export “\(url.lastPathComponent)”")
                    ShellAlerts.show(error, title: "Couldn't export “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
                }
            }
        }
        if let w = SessionWindows.shared.window(for: s) { panel.beginSheetModal(for: w, completionHandler: run) } else { run(panel.runModal()) }
    }

    /// Keep the panel's replacement approval while the person decides about the layers.
    static func exportCopy(from s: EditorSession, document: Document, to url: URL, replacing file: FileRecord,
                           format: ExportFormat, options: ExportOptions, confirm: PSDSaveWarning.Confirm = PSDSaveWarning.present,
                           retry: @escaping PSBRetry.Choose = PSBRetry.choose,
                           completion: @escaping (URL, Result<Void, any Error>) -> Void) {
        let source = s.protectedPSD
        func submit(_ copy: Document, to url: URL, replacing file: FileRecord, format: ExportFormat) {
            s.showMessage("Exporting “\(url.lastPathComponent)”…")
            let task = export(from: s, to: [url], replacing: [file], format: format, source: source) {
                try exportDocument(copy, format: format, options: options, to: url)
            }
            Task {
                let result = await task.value
                guard format == .psd, case .failure(let limit as PSDSizeLimit) = result else {
                    completion(url, result)
                    return
                }
                retry(s, url, limit, true) { chosen in
                    guard let chosen else { completion(url, .failure(WriteCancelled())); return }
                    submit(copy, to: chosen.url, replacing: chosen.record, format: .psb)
                }
            }
        }
        guard format.isPSD else { submit(document, to: url, replacing: file, format: format); return }
        do { try format.validateDestination(url) }
        catch { completion(url, .failure(error)); return }
        PSDSaveWarning.approve(s, url: url, document: document, exporting: true, confirm: confirm) { choice, copy in
            switch choice {
            case .savePSD: submit(copy, to: url, replacing: file, format: format)
            case .saveChroma:
                saveAs(s, format: .chroma, completion: nil)
                completion(url, .failure(WriteCancelled()))
            case .cancel: completion(url, .failure(WriteCancelled()))
            }
        }
    }

    /// Queues an export of a snapshot of `s` behind the saves and exports already asked for at `urls`. Call it when the
    /// person chooses the destination, before anything can yield the main actor. They agreed to replace `files`, or what
    /// is there now.
    static func export<Value: Sendable>(from s: EditorSession, to urls: [URL], replacing files: [FileRecord]? = nil, format: ExportFormat,
                                        source: ProtectedPSD? = nil,
                                        _ write: @escaping @Sendable () throws -> Value) -> Task<Result<Value, any Error>, Never> {
        let source = source ?? s.protectedPSD
        let files = files ?? urls.map(FileRecord.init), claim = WriteClaim(), id = UUID()
        let result = inOrder(id, for: s, claim, urls, isExport: true, to: Task { files.map(\.place) },
                       stopped: .failure(WriteCancelled()), write: { left -> Result<Value, any Error> in
            for (url, file) in zip(urls, files) {
                claim.allow(left.last { $0.place == file.place } ?? file, at: url)
            }
            while !claim.isStopped {
                for url in urls {
                    guard await approve(url, for: s, claim, id, source: source, isSave: false) == .replace else { return .failure(WriteCancelled()) }
                }
                let result = await runExport(format: format) { try DocumentIO.$replacementPolicy.withValue(claim, operation: write) }
                if case .failure(IOError.destinationChanged) = result { continue }
                return result
            }
            return .failure(WriteCancelled())
        }, replaced: { change, _ in
            // The file is a copy with choices of its own, so no state in the history is the one on disk until the next Save.
            // An export takes no file over, but what another window saved there is gone. Its next Save asks first.
            for owner in s.app.owners(of: change.url, file: change.replaced, or: s) {
                owner.markNeverSaved()
                if owner === s {
                    s.fileRecord = s.canSaveInPlace ? change.written.rememberingContents(at: change.url) : change.written
                } else {
                    owner.showMessage("An export from another window replaced “\(change.url.lastPathComponent)”. Save this version to keep it.")
                }
            }
        }, settle: { result, _ in
            guard case .failure(let error) = result else { return false }
            return !(error is WriteCancelled)
        })
        writes[id]?.exported = Array(zip(urls, files))
        return result
    }

    /// The person stopped it, or was asked about a file that changed and kept that one.
    struct WriteCancelled: Error {}

    // The software AV1 encoder waits on dispatch work. Keep its synchronous calls
    // off Swift's cooperative executor and limit AVIF writes to one at a time.
    nonisolated private static let avifExportQueue = DispatchQueue(label: "com.bsuite.chroma.avif-export", qos: .userInitiated)

    nonisolated static func runExport<Value: Sendable>(format: ExportFormat, _ write: @escaping @Sendable () throws -> Value) async
        -> Result<Value, any Error> {
        if format == .avif {
            return await withCheckedContinuation { continuation in
                avifExportQueue.async { continuation.resume(returning: Result(catching: write)) }
            }
        }
        let byteLimit = DocumentIO.psdByteLimit
        return await Task.detached(priority: .userInitiated) {
            DocumentIO.$psdByteLimit.withValue(byteLimit) { Result(catching: write) }
        }.value
    }

    /// Runs on the file worker with the snapshot captured by the initiating action.
    nonisolated static func exportDocument(_ document: Document, format: ExportFormat, options: ExportOptions,
                                           to url: URL) throws {
        try format.validateDestination(url)
        try DocumentIO.withFixedDestinations([url]) {
            try encodeDocument(document, format: format, options: options, to: url)
        }
    }

    nonisolated private static func encodeDocument(_ document: Document, format: ExportFormat, options: ExportOptions,
                                                   to url: URL) throws {
        if let reason = format.unavailableReason(in: document.colorMode) { throw IOError.unsupportedFormat(reason) }
        if format.isPSD {
            try DocumentIO.validatePSDGroupDepth(document)
            if format == .psd, PSDSizeLimit.requiresPSB(document.size) { throw PSDSizeLimit.dimensions }
        }
        if DocumentIO.canExportExact16Rows(document, format: format, options: options) {
            return try DocumentIO.exportExact16(document, format: format, options: options, to: url)
        }
        if document.colorMode == .cmyk {
            return try DocumentIO.exportInks(document, format: format, options: options, to: url)
        }
        switch format {
        case .chroma:
            try DocumentIO.exportNative(document, workingPreview: styledNativePreview(document), options: options, to: url)
        case .psd, .psb:
            let composite = try Compositor.exportSource(for: document)
            try DocumentIO.writePSD(document, composite: composite, options: options, to: url)
        default:
            let composite: any CompositeBandSource
            if format.isHDR {
                if let direct = DocumentIO.directFloatExportSource(document) {
                    composite = direct
                } else {
                    composite = try Compositor.exportFloatSource(for: document)
                }
            } else if options.scale != 1 {
                composite = try Compositor.exportFloatSource(for: document)
            } else {
                composite = try Compositor.exportSource(for: document)
            }
            try DocumentIO.export(document: document, composite: composite, format: format, options: options, to: url)
        }
    }

    // MARK: Close

    /// Check only clean documents, after edits and writes have settled. Keep the result for one pass
    /// through Close or Quit, and ignore it if a save or rename changed the window's file meanwhile.
    struct ClosingFile {
        let session: EditorSession
        private let url: URL
        private let record: FileRecord?
        private let revision: Int

        init?(_ session: EditorSession, after checked: ClosingFile? = nil) {
            guard !session.isDirty, let url = session.fileURL, checked?.isCurrent != true else { return nil }
            self.session = session
            self.url = url
            record = session.fileRecord
            revision = session.fileRevision
        }

        private var isCurrent: Bool { session.fileURL == url && session.fileRevision == revision }

        /// One deadline for every volume. A server that doesn't answer isn't evidence of a deletion.
        /// The workers only send answers, so one that returns late can't change a window.
        static func check(_ files: [ClosingFile], missing: @escaping @Sendable (URL, FileRecord?) -> Bool = { url, record in
            var info = stat()
            return lstat(url.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR) && record?.moved(from: url) == nil
        }) async {
            let (answers, sender) = AsyncStream<(Int, Bool)>.makeStream()
            let deadline = Task {
                try await Task.sleep(for: .milliseconds(500))
                sender.finish()
            }
            defer { deadline.cancel() }
            for (index, file) in files.enumerated() {
                DispatchQueue.global(qos: .userInitiated).async { [url = file.url, record = file.record] in
                    sender.yield((index, missing(url, record)))
                }
            }
            for await (index, missing) in answers.prefix(files.count) {
                let file = files[index]
                if missing && file.isCurrent { file.session.markFileMissing() }
            }
        }
    }

    /// What Close and Quit are waiting for, by the session of an edit or by the write, so both share one question.
    private static var waits: [UUID: Task<Bool, Never>] = [:]

    private static func sharedWait(_ id: UUID, _ body: @escaping () async -> Bool) async -> Bool {
        if let wait = waits[id] { return await wait.value }
        let wait = Task { await body() }
        waits[id] = wait
        defer { waits[id] = nil }
        return await wait.value
    }

    /// Waits for an edit that is still on a worker, so what follows sees its result. False means the person cancelled.
    static func finishRunningEdit(of s: EditorSession) async -> Bool {
        await sharedWait(s.id) {
            while let edit = s.runningEdit {
                switch await offerToStop(edit.id, "“\(edit.name)” is still running in “\(s.displayName)”.",
                                         "The document closes or asks to save when it finishes. If you stop it, its result is left out.",
                                         in: s, end: { await edit.task.value }) {
                case .alertFirstButtonReturn: return false
                case .alertSecondButtonReturn: if s.runningEdit?.id == edit.id { s.stopRunningEdit() }
                default: break
                }
            }
            return true
        }
    }

    /// Takes back each question that is on screen, or about to be, as if the work had ended.
    private static var withdrawals: [UUID: () -> Void] = [:]
    private static func withdrawQuestion(_ id: UUID) { withdrawals.removeValue(forKey: id)?() }

    /// Returns when the work ends. After half a second it asks whether to stop it, because a slow or unreachable file can
    /// hold a worker for good, and the question goes away if the work ends first. It never holds the main thread, which the
    /// work needs to report back. It is a sheet on the session's window, or gets a window of its own when that one is
    /// closed or shows another sheet: the Export dialog stays there until its export ends. `waits` tells while the other
    /// sheet belongs to the same work and has to be answered first.
    private static func offerToStop(_ id: UUID, _ message: String, _ detail: String, in s: EditorSession, waits: @escaping () -> Bool = { false },
                                    end: @escaping () async -> Void) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop").hasDestructiveAction = true
        return await withCheckedContinuation { continuation in
            var isAnswered = false
            var standalone: StandaloneQuestion?
            @MainActor func reply(_ response: NSApplication.ModalResponse) {
                guard !isAnswered else { return }
                isAnswered = true
                withdrawals[id] = nil
                standalone?.close()
                standalone = nil
                continuation.resume(returning: response)
            }
            let question = Task {
                try await Task.sleep(for: .milliseconds(500))
                while waits() {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                if let window = SessionWindows.shared.window(for: s), window.attachedSheet == nil {
                    reply(await ShellAlerts.ask(alert, in: window))
                } else {
                    standalone = StandaloneQuestion(alert, reply: reply)
                }
            }
            withdrawals[id] = {
                question.cancel()
                if let parent = alert.window.sheetParent {
                    parent.endSheet(alert.window, returnCode: .OK)
                    alert.window.orderOut(nil)
                }
                reply(.OK)
            }
            Task {
                await end()
                if !isAnswered { withdrawQuestion(id) }
            }
        }
    }

    /// Everyone waiting to hear whether a session may close. Close and Quit can both ask while a save runs.
    private struct CloseRequest {
        let attempt = UUID()
        let save: (EditorSession, @escaping (Bool) -> Void) -> Void
        var replies: [(Bool) -> Void]
    }
    private static var closeRequests: [UUID: CloseRequest] = [:]

    /// Asks to save `s` if it has unsaved changes. `proceed(true)` means the window may close.
    /// A request made before an earlier one is settled shares its answer.
    static func confirmClose(_ s: EditorSession, in window: NSWindow,
                             save: @escaping (EditorSession, @escaping (Bool) -> Void) -> Void = { DocumentActions.save($0, completion: $1) },
                             proceed: @escaping (Bool) -> Void) {
        if closeRequests[s.id] != nil {
            closeRequests[s.id]?.replies.append(proceed)
            return
        }
        let request = CloseRequest(save: save, replies: [proceed])
        closeRequests[s.id] = request
        reviewClose(s, in: window, request.attempt)
    }

    /// Answers the request, unless it was answered before. A save it started can end later than that.
    private static func settleClose(_ s: EditorSession, _ attempt: UUID, _ ok: Bool) {
        guard closeRequests[s.id]?.attempt == attempt else { return }
        closeRequests.removeValue(forKey: s.id)?.replies.forEach { $0(ok) }
    }

    private static func reviewClose(_ s: EditorSession, in window: NSWindow, _ attempt: UUID, checked: ClosingFile? = nil) {
        guard let request = closeRequests[s.id], request.attempt == attempt else { return }
        func proceed(_ ok: Bool) { settleClose(s, attempt, ok) }
        guard !s.app.psbQuestions.values.contains(s.id) else { proceed(false); return }
        s.endPendingToolEdits()
        if s.runningEdit != nil {
            Task {
                if await finishRunningEdit(of: s) { reviewClose(s, in: window, attempt) } else { proceed(false) }
            }
            return
        }
        // A running write decides what is left to ask about: a save can cover every edit or fail, and an export can
        // replace the file that has this version.
        if let write = writeBeforeClosing(s) {
            Task {
                if await finishWrite(write, for: s) { reviewClose(s, in: window, attempt) } else { proceed(false) }
            }
            return
        }
        if let file = ClosingFile(s, after: checked) {
            Task {
                await ClosingFile.check([file])
                reviewClose(s, in: window, attempt, checked: file)
            }
            return
        }
        guard s.isDirty else { proceed(true); return }
        // The window can close while a save runs, and a sheet on a closed window is never answered.
        guard SessionWindows.shared.contains(window) else { proceed(false); return }
        let alert = NSAlert()
        if s.fileIsMissing {
            alert.messageText = "Do you want to save “\(s.displayName)” before closing?"
            alert.informativeText = "The file was moved or deleted. This window may hold the only copy."
        } else {
            alert.messageText = "Do you want to save the changes made to “\(s.displayName)”?"
            alert.informativeText = "Your changes will be lost if you don't save them."
        }
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let dontSave = alert.addButton(withTitle: "Don't Save")
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        let asked = s.editState
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn:
                request.save(s) { ok in
                    if ok { reviewClose(s, in: window, attempt) } else { proceed(false) }
                }
            // The answer covers the document as it was when the question came up.
            case .alertThirdButtonReturn: if s.editState == asked { proceed(true) } else { reviewClose(s, in: window, attempt) }
            default: proceed(false)
            }
        }
    }

    /// File ▸ Close All.
    public static func closeAll() {
        for (_, w) in SessionWindows.shared.documentWindows { w.performClose(nil) }
    }
}

/// The format menu in the Save As panel.
@MainActor
final class FormatPicker: NSObject {
    let view: NSView
    private let popup: NSPopUpButton
    private weak var panel: NSSavePanel?
    private(set) var selected: SaveFormat

    init(panel: NSSavePanel, selected initial: SaveFormat, document: Document) {
        self.panel = panel
        let nativeReason = DocumentIO.nativeGroupDepthReason(document)
        let psdReason = ExportFormat.psd.unavailableReason(in: document.colorMode, size: document.size)
        let needsPSB = (nativeReason != nil && initial == .chroma) || (psdReason != nil && initial == .psd)
        selected = needsPSB ? .psb : initial
        Self.apply(selected, to: panel)
        popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: SaveFormat.allCases.map(\.title))
        for (format, reason) in [(SaveFormat.chroma, nativeReason), (.psd, psdReason)] {
            guard let reason else { continue }
            popup.autoenablesItems = false
            popup.item(withTitle: format.title)?.isEnabled = false
            panel.message = [panel.message, reason].filter { !$0.isEmpty }.joined(separator: " ")
        }
        popup.selectItem(at: SaveFormat.allCases.firstIndex(of: selected) ?? 0)
        popup.setAccessibilityLabel("Format")
        popup.toolTip = "Choose PSB for files larger than 2 GiB. Use Export for JPEG or TIFF."
        let label = NSTextField(labelWithString: "Format:")
        let stack = NSStackView(views: [label, popup])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        view = stack
        super.init()
        popup.target = self
        popup.action = #selector(changed)
    }

    @objc private func changed() {
        selected = SaveFormat.allCases[max(popup.indexOfSelectedItem, 0)]
        if let panel { Self.apply(selected, to: panel) }
    }

    private static func apply(_ format: SaveFormat, to panel: NSSavePanel) {
        let name = panel.nameFieldStringValue as NSString
        panel.allowedContentTypes = [format.type]
        if let previous = SaveFormat(rawValue: name.pathExtension.lowercased()), previous != format {
            panel.nameFieldStringValue = name.deletingPathExtension + "." + format.rawValue
        }
    }
}

/// Keeps SwiftUI's window delegate but asks before closing a window with unsaved changes.
@MainActor
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    // Read from responds(to:)/forwardingTarget(for:), which AppKit calls on the main thread.
    nonisolated(unsafe) private let original: (any NSWindowDelegate)?
    private weak var window: NSWindow?
    private weak var session: EditorSession?
    private var confirmed = false

    init(window: NSWindow, session: EditorSession) {
        original = window.delegate
        self.window = window
        self.session = session
        super.init()
        window.delegate = self
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }
    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        (original?.responds(to: aSelector) ?? false) ? original : nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if confirmed { return original?.windowShouldClose?(sender) ?? true }
        // A pending transform commits first, so closing asks to save it instead of dropping it silently.
        session?.endPendingToolEdits()
        guard let s = session, s.isDirty || s.fileURL != nil || DocumentActions.isWriting(s) || s.runningEdit != nil else {
            return original?.windowShouldClose?(sender) ?? true
        }
        DocumentActions.confirmClose(s, in: sender) { [weak self, weak sender] ok in
            guard ok, let self, let sender else { return }
            if !s.isDirty, original?.windowShouldClose?(sender) == false { return }
            confirmed = true
            sender.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        original?.windowWillClose?(notification)
        if let s = session {
            if s.activeDialog != nil { s.activeDialog = nil }
            AppModel.shared.close(s)
        }
        if let w = window { SessionWindows.shared.unregister(w) }
    }
}

extension EditorSession {
    /// Marks the state at history entry `entry` (when the save started) as the one on disk.
    func markSaved(to url: URL, record: FileRecord?, at entry: UUID, pixelAspectRatio: PixelAspectRatio) {
        setFile(url, record: record)
        requiresSaveAs = false
        psdImportLosses.removeAll()
        setSavedEntry(entry, pixelAspectRatio: pixelAspectRatio)
    }
}
