// File-menu flows: open, save, save as, export, close with unsaved changes. Writes run off the main thread on a
// value copy of the document so typing stays responsive.
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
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
    case chroma, psd
    var type: UTType { self == .chroma ? DocumentIO.chromaType : (UTType(filenameExtension: "psd") ?? .data) }
    var title: String { self == .chroma ? "Chroma Document" : "PSD Document" }
    init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "chroma": self = .chroma
        case "psd": self = .psd
        default: return nil
        }
    }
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

    private typealias Destination = Task<(url: URL, key: SaveDestination?), Never>

    /// `following` is the record of a file that Save may follow to where it was moved.
    private static func destination(for s: EditorSession, url: URL, resolved: Bool = false, following record: FileRecord? = nil) -> Destination {
        if let pending = sessionWrites[s.id], pending.url == url { return pending.destination }
        let bound = resolved || s.fileURL?.path == url.path
        return Task.detached(priority: .userInitiated) {
            let target = record?.moved(from: url) ?? (bound ? url : DocumentFile(url).url)
            return (target, SaveDestination(target))
        }
    }

    private struct SaveSnapshot {
        var document: Document
        let entry: UUID
        let conversion: InkConversionSettings

        init(_ session: EditorSession) {
            session.endPendingToolEdits()
            document = session.committedDocument
            entry = session.history.current.id
            conversion = session.app.colorSettings.conversion
        }
    }

    private struct PendingSave {
        let id: UUID
        let url: URL
        let format: SaveFormat
        let destination: Destination
        let finish: () async -> Void
    }
    /// The last save each session asked for.
    private static var sessionWrites: [UUID: PendingSave] = [:]

    private struct PendingWrite {
        let destinations: Task<[SaveDestination?], Never>
        let finish: () async -> Void
    }
    /// Every save and export that hasn't finished, whichever window or command asked for it.
    private static var writes: [UUID: PendingWrite] = [:]
    static var hasPendingWrites: Bool { !writes.isEmpty }

    static func waitForWrites() async {
        while let pending = writes.values.first { await pending.finish() }
    }

    /// Runs `write` once the earlier writes to any of its destinations have ended, whether or not they succeeded, then
    /// `settle` with what it returned. Two windows may name the same file, and Save As can change one window's target,
    /// so a session's save also follows its `previous` one. The order is fixed here, before the main actor yields.
    private static func inOrder<Value: Sendable>(_ id: UUID = UUID(), to destinations: Task<[SaveDestination?], Never>,
                                                 after previous: UUID? = nil, write: @escaping () async -> Value,
                                                 settle: @escaping (Value) -> Void) -> Task<Value, Never> {
        let predecessors = writes
        let task = Task {
            let mine = await destinations.value
            for (prior, pending) in predecessors {
                let theirs = await pending.destinations.value
                // If a provider cannot identify its volume, conservatively preserve submission order.
                if prior == previous || mine.contains(nil) || theirs.contains(nil) || !Set(mine).isDisjoint(with: theirs) {
                    await pending.finish()
                }
            }
            let value = await write()
            writes[id] = nil
            settle(value)
            return value
        }
        writes[id] = PendingWrite(destinations: destinations, finish: { _ = await task.value })
        return task
    }

    /// File ▸ Save. Documents from flat formats (or never saved) go through Save As.
    public static func save(_ s: EditorSession, completion: ((Bool) -> Void)? = nil) {
        save(s, confirm: PSDSaveWarning.present, completion: completion)
    }

    static func save(_ s: EditorSession, confirm: PSDSaveWarning.Confirm, completion: ((Bool) -> Void)?) {
        if let pending = sessionWrites[s.id] {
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
                      completion: ((Bool) -> Void)?) {
        // Save uses the open file or pending destination. Save As resolves the panel choice at acceptance.
        do {
            let output: ExportFormat = format == .chroma ? .chroma : .psd
            try output.validateDestination(url)
        } catch {
            ShellAlerts.show(error, title: "Couldn't save “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
            completion?(false)
            return
        }
        let bound = destination(for: s, url: url, resolved: true, following: inPlace ? s.fileRecord : nil)
        var snapshot = SaveSnapshot(s)
        let losses = format == .psd ? DocumentIO.psdSaveLosses(in: snapshot.document) : []
        func submit() {
            enqueueWrite(s, snapshot: snapshot, to: url, format: format, inPlace: inPlace, destination: bound, completion: completion)
        }
        guard !s.acceptedPSDLosses.isSuperset(of: losses) else {
            submit()
            return
        }
        confirm(s, url, losses) { choice in
            switch choice {
            case .savePSD:
                s.acceptedPSDLosses.formUnion(losses.filter {
                    switch $0 {
                    case .omittedVectorMasks, .replacedPixelMasks, .omittedPaths: false
                    default: true
                    }
                })
                snapshot.document = DocumentIO.withoutDistantPSDPaths(snapshot.document)
                submit()
            case .saveChroma: saveAs(s, format: .chroma, completion: completion)
            case .cancel: completion?(false)
            }
        }
    }

    /// File ▸ Save As: Chroma or PSD.
    public static func saveAs(_ s: EditorSession, completion: ((Bool) -> Void)? = nil) {
        let initial = s.canSaveInPlace ? s.fileURL.flatMap(SaveFormat.init(url:)) : nil
        saveAs(s, format: initial ?? .chroma, completion: completion)
    }

    private static func saveAs(_ s: EditorSession, format initial: SaveFormat, completion: ((Bool) -> Void)?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [initial.type]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = s.displayName
        if let dir = s.fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        let picker = FormatPicker(panel: panel, selected: initial)
        panel.accessoryView = picker.view

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url?.resolvingSymlinksInPath() else { completion?(false); return }
            panel.orderOut(nil) // The PSD warning can follow on the same window.
            write(s, to: url, format: picker.selected, confirm: PSDSaveWarning.present, completion: completion)
        }
        if let w = SessionWindows.shared.window(for: s) { panel.beginSheetModal(for: w, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }

    /// Writes the committed document in the background, then marks the session saved.
    static func write(_ s: EditorSession, to url: URL, format: SaveFormat,
                      writer: (@Sendable (Document, SaveFormat, URL) throws -> Void)? = nil,
                      completion: ((Bool) -> Void)?) {
        enqueueWrite(s, snapshot: SaveSnapshot(s), to: url, format: format, destination: destination(for: s, url: url),
                     writer: writer, completion: completion)
    }

    private static func enqueueWrite(_ s: EditorSession, snapshot: SaveSnapshot, to url: URL, format: SaveFormat,
                                     inPlace: Bool = false, destination: Destination,
                                     writer: (@Sendable (Document, SaveFormat, URL) throws -> Void)? = nil,
                                     completion: ((Bool) -> Void)?) {
        let doc = snapshot.document, entry = snapshot.entry
        let labConversion = snapshot.conversion
        s.isSaving = true
        s.showMessage("Saving “\(url.lastPathComponent)”…")
        let id = UUID()
        let task = inOrder(id, to: Task { [await destination.value.key] }, after: sessionWrites[s.id]?.id, write: { () async -> SaveOutcome in
            let (target, key) = await destination.value
            // Ask in this save's turn, when what the earlier writes left is there to compare.
            if inPlace, let difference = await difference(for: s, at: target, key, requested: url) {
                switch await FileChangeWarning.ask(s, about: target, difference) {
                case .replace: break
                case .saveAs: return .elsewhere
                case .cancel: return .cancelled
                }
            }
            return await Task.detached(priority: .userInitiated) { () -> SaveOutcome in
                do {
                    if let key, SaveDestination(target) != key {
                        throw IOError.writeFailed("the destination folder changed. Choose a new location with Save As.")
                    }
                    try DocumentIO.withFixedDestinations([target]) {
                        if let writer { try writer(doc, format, target) }
                        else { try writeSnapshot(doc, format, target, labConversion: labConversion) }
                    }
                    return .saved(target, FileRecord(target))
                } catch { return .failed(error) }
            }.value
        }, settle: { outcome in
            if sessionWrites[s.id]?.id == id { sessionWrites[s.id] = nil }
            s.isSaving = sessionWrites[s.id] != nil
            switch outcome {
            case .saved(let target, let record):
                // A file belongs to one window. The person chose to replace it here, and nothing in the others is lost.
                for other in s.app.otherOwners(of: target, at: record.place, than: s) { other.loseFile() }
                s.markSaved(to: target, record: record, at: entry, pixelAspectRatio: doc.pixelAspectRatio)
                RecentDocuments.shared.add(target)
                s.showMessage("Saved “\(url.lastPathComponent)”")
                completion?(true)
            case .elsewhere:
                s.showMessage("“\(url.lastPathComponent)” wasn't saved")
                saveAs(s, format: format, completion: completion)
            case .cancelled:
                s.showMessage("“\(url.lastPathComponent)” wasn't saved")
                completion?(false)
            case .failed(let error):
                s.showMessage("Couldn't save “\(url.lastPathComponent)”")
                ShellAlerts.show(error, title: "Couldn't save “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
                completion?(false)
            }
        })
        sessionWrites[s.id] = PendingSave(id: id, url: url, format: format, destination: destination, finish: { _ = await task.value })
    }

    private enum SaveOutcome: Sendable {
        case saved(URL, FileRecord), failed(any Error)
        /// The person chose Save As or Cancel when asked about the file.
        case elsewhere, cancelled
    }

    /// What Save has to ask about before it writes to `target`, if anything.
    private static func difference(for s: EditorSession, at target: URL, _ place: SaveDestination?,
                                   requested url: URL) async -> FileRecord.Difference? {
        // Another window can take the file while this save waits for its turn.
        guard s.app.otherOwners(of: target, at: place, than: s).isEmpty else { return .changed }
        // A name that a Save As panel gave, and that never became this window's file, was approved there.
        guard let record = s.fileRecord, let file = s.fileURL?.path, file == url.path || file == target.path else { return nil }
        return await Task.detached(priority: .userInitiated) { record.difference(at: target) }.value
    }

    nonisolated private static func writeSnapshot(_ doc: Document, _ format: SaveFormat, _ url: URL,
                                                   labConversion: InkConversionSettings) throws {
        switch format {
        case .psd:
            var options = ExportOptions()
            options.labConversion = labConversion
            options.includeLocation = true
            try exportDocument(doc, format: .psd, options: options, to: url)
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
        if let type = format.imageIODestinationType { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = s.displayName + "." + format.fileExtension
        let run: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
            s.endPendingToolEdits()
            let doc = s.committedDocument
            var sharing = ExportOptions()
            sharing.sixteenBit = doc.exact16BitEditingUnavailableReason != nil
            s.app.preferences.share(in: &sharing)
            let options = sharing
            s.showMessage("Exporting “\(url.lastPathComponent)”…")
            let export = export(from: s, to: [url], format: format) {
                try exportDocument(doc, format: format, options: options, to: url)
            }
            Task {
                switch await export.value {
                case .success: s.showMessage("Exported “\(url.lastPathComponent)”")
                case .failure(let error):
                    s.showMessage("Couldn't export “\(url.lastPathComponent)”")
                    ShellAlerts.show(error, title: "Couldn't export “\(url.lastPathComponent)”", in: SessionWindows.shared.window(for: s))
                }
            }
        }
        if let w = SessionWindows.shared.window(for: s) { panel.beginSheetModal(for: w, completionHandler: run) } else { run(panel.runModal()) }
    }

    /// Queues an export of a snapshot of `s` behind the saves and exports already asked for at `urls`. Call it when the
    /// person chooses the destination, before anything can yield the main actor.
    static func export<Value: Sendable>(from s: EditorSession, to urls: [URL], format: ExportFormat,
                                        _ write: @escaping @Sendable () throws -> Value) -> Task<Result<Value, any Error>, Never> {
        let destinations = Task.detached(priority: .userInitiated) { urls.map(SaveDestination.init) }
        let export = inOrder(to: destinations, write: { () async -> (result: Result<Value, any Error>, records: [FileRecord]) in
            let result = await runExport(format: format, write)
            // Only a layered file can be one that a window saves to.
            guard format.isLayered, case .success = result else { return (result, []) }
            return (result, await Task.detached(priority: .userInitiated) { urls.map(FileRecord.init) }.value)
        }, settle: { export in
            for (url, record) in zip(urls, export.records) {
                if s.fileURL?.path == url.path { s.fileRecord = record }
                // An export takes no file over, but what another window saved there is gone. Its next Save asks first.
                for other in s.app.otherOwners(of: url, at: record.place, than: s) {
                    other.markNeverSaved()
                    other.showMessage("An export from another window replaced “\(url.lastPathComponent)”. Save this version to keep it.")
                }
            }
        })
        return Task { await export.value.result }
    }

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
        return await Task.detached(priority: .userInitiated) { Result(catching: write) }.value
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
        if format == .psd { try DocumentIO.validatePSDGroupDepth(document) }
        if DocumentIO.canExportExact16Rows(document, format: format, options: options) {
            return try DocumentIO.exportExact16(document, format: format, options: options, to: url)
        }
        if document.colorMode == .cmyk {
            return try DocumentIO.exportInks(document, format: format, options: options, to: url)
        }
        switch format {
        case .chroma:
            try DocumentIO.exportNative(document, workingPreview: styledNativePreview(document), options: options, to: url)
        case .psd:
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

    /// Sessions whose running edit Close or Quit is waiting for, so both share one question.
    private static var editWaits: [UUID: Task<Bool, Never>] = [:]

    /// Waits for an edit that is still on a worker, so what follows sees its result. False means the person cancelled.
    static func finishRunningEdit(of s: EditorSession) async -> Bool {
        if let wait = editWaits[s.id] { return await wait.value }
        let wait = Task {
            while let edit = s.runningEdit {
                switch await answer(for: edit, in: s) {
                case .alertFirstButtonReturn: return false
                case .alertSecondButtonReturn: if s.runningEdit?.id == edit.id { s.stopRunningEdit() }
                default: break
                }
            }
            return true
        }
        editWaits[s.id] = wait
        defer { editWaits[s.id] = nil }
        return await wait.value
    }

    /// Returns when the edit ends. After half a second it asks, because a slow or unreachable file can hold the worker
    /// for good, and the question goes away if the edit ends first.
    private static func answer(for edit: RunningEdit, in s: EditorSession) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "“\(edit.name)” is still running in “\(s.displayName)”."
        alert.informativeText = "The document closes or asks to save when it finishes. If you stop it, its result is left out."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop").hasDestructiveAction = true
        return await withCheckedContinuation { continuation in
            var isAnswered = false
            func reply(_ response: NSApplication.ModalResponse) {
                guard !isAnswered else { return }
                isAnswered = true
                continuation.resume(returning: response)
            }
            let question = Task {
                try await Task.sleep(for: .milliseconds(500))
                // Only a sheet can go away by itself: an alert of its own would hold the main thread. Let another sheet go first.
                while SessionWindows.shared.window(for: s).map({ $0.attachedSheet != nil }) ?? true {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard s.runningEdit?.id == edit.id else { return reply(.OK) }
                reply(await ShellAlerts.ask(alert, in: SessionWindows.shared.window(for: s)))
            }
            Task {
                await edit.task.value
                question.cancel()
                if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .OK) }
                reply(.OK)
            }
        }
    }

    /// Everyone waiting to hear whether a session may close. Close and Quit can both ask while a save runs.
    private static var closeReplies: [UUID: [(Bool) -> Void]] = [:]

    /// Asks to save `s` if it has unsaved changes. `proceed(true)` means the window may close.
    /// A request made before an earlier one is settled shares its answer.
    static func confirmClose(_ s: EditorSession, in window: NSWindow, proceed: @escaping (Bool) -> Void) {
        closeReplies[s.id, default: []].append(proceed)
        guard closeReplies[s.id]?.count == 1 else { return }
        reviewClose(s, in: window) { ok in
            closeReplies.removeValue(forKey: s.id)?.forEach { $0(ok) }
        }
    }

    private static func reviewClose(_ s: EditorSession, in window: NSWindow, proceed: @escaping (Bool) -> Void) {
        s.endPendingToolEdits()
        if s.runningEdit != nil {
            Task {
                if await finishRunningEdit(of: s) { reviewClose(s, in: window, proceed: proceed) } else { proceed(false) }
            }
            return
        }
        // A running save decides what is left to ask about: it can cover every edit, or fail.
        if let pending = sessionWrites[s.id] {
            Task {
                await pending.finish()
                reviewClose(s, in: window, proceed: proceed)
            }
            return
        }
        guard s.isDirty else { proceed(true); return }
        // The window can close while a save runs, and a sheet on a closed window is never answered.
        guard SessionWindows.shared.contains(window) else { proceed(false); return }
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes made to “\(s.displayName)”?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let dontSave = alert.addButton(withTitle: "Don't Save")
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        let asked = s.editState
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn:
                save(s) { ok in
                    guard ok else { proceed(false); return }
                    reviewClose(s, in: window, proceed: proceed)
                }
            // The answer covers the document as it was when the question came up.
            case .alertThirdButtonReturn: if s.editState == asked { proceed(true) } else { reviewClose(s, in: window, proceed: proceed) }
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
private final class FormatPicker: NSObject {
    let view: NSView
    private let popup: NSPopUpButton
    private weak var panel: NSSavePanel?
    private(set) var selected: SaveFormat

    init(panel: NSSavePanel, selected: SaveFormat) {
        self.panel = panel
        self.selected = selected
        popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: SaveFormat.allCases.map(\.title))
        popup.selectItem(at: SaveFormat.allCases.firstIndex(of: selected) ?? 0)
        popup.setAccessibilityLabel("Format")
        popup.toolTip = "Choose a layered format. Use Export for JPEG or TIFF."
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
        panel?.allowedContentTypes = [selected.type]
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
        guard let s = session, s.isDirty || s.isSaving || s.runningEdit != nil else { return original?.windowShouldClose?(sender) ?? true }
        DocumentActions.confirmClose(s, in: sender) { [weak self, weak sender] ok in
            guard ok, let self, let sender else { return }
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
        setSavedEntry(entry, pixelAspectRatio: pixelAspectRatio)
    }
}
