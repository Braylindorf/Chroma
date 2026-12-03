// File ▸ Export, Help ▸ Keyboard Shortcuts, and About.
import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export

/// The "16 bits per channel" switch for a format and document: what the exported file holds, and why the switch
/// is disabled when the format or the document decides that.
struct ExportDepth: Equatable {
    /// Whether the file holds 16 bits per channel.
    var isSixteenBit: Bool
    /// Why the switch can't change the file. Nil when it can.
    var fixedReason: String?

    /// `depth` is the document's, and `requested` is what the person last chose for a format that offers the choice.
    init(_ format: ExportFormat, depth: BitDepth, requested: Bool) {
        // TIFF and PSD widen 8 bits on request and otherwise keep the document's depth.
        let keepsDepth = format == .chroma || (depth != .eight && (format == .tiff || format == .psd))
        if format == .exr {
            isSixteenBit = requested
            fixedReason = nil
        } else if format == .hdr {
            isSixteenBit = false
            fixedReason = "Radiance uses RGBE with a shared exponent."
        } else if keepsDepth {
            isSixteenBit = depth == .sixteen
            fixedReason = "\(format.displayName) keeps this document's \(depth.rawValue) bit\(depth == .one ? "" : "s") per channel."
        } else if format == .png || format == .tiff || format == .psd {
            isSixteenBit = requested
            fixedReason = nil
        } else {
            isSixteenBit = false
            fixedReason = "\(format.displayName) exports at 8 bits per channel."
        }
    }
}

extension ExportFormat {
    /// Why Scale can't change the file. Nil when it can.
    func scaleReason(in mode: ColorMode) -> String? {
        if isLayered { return "\(displayName) saves at full size." }
        return mode == .cmyk ? "CMYK documents export at full size." : nil
    }

    /// Why color metadata is fixed. Nil when Embed color profile decides.
    func profileReason(in mode: ColorMode) -> String? {
        if self == .chroma { return "\(displayName) always keeps the document's color profile." }
        if isHDR { return "\(displayName) stores RGB chromaticities in its header." }
        return mode == .cmyk ? "CMYK files embed the working profile." : nil
    }
}

struct ExportDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var format: ExportFormat
    @State private var quality = 90.0
    @State private var scale = 100.0
    @State private var sixteenBit = false
    @State private var exrHalf: Bool?
    @State private var embedProfile = true
    @State private var error: String?
    @State private var isExporting = false

    init(initialFormat: ExportFormat = .png) {
        _format = State(initialValue: initialFormat)
    }

    var body: some View {
        let doc = session.snapshot
        let exact = session.menuFacts.exact16Reason != nil
        let depth = ExportDepth(format, depth: doc.bitDepth, requested: format == .exr ? (exrHalf ?? (doc.bitDepth != .thirtyTwo)) : sixteenBit)
        let profileReason = format.profileReason(in: doc.colorMode)
        let outputScale = format.scaleReason(in: doc.colorMode) == nil ? scale : 100
        let w = max(1, Int((Double(doc.size.width) * outputScale / 100).rounded()))
        let h = max(1, Int((Double(doc.size.height) * outputScale / 100).rounded()))
        DialogFrame(title: "Export", okTitle: "Export…", okDisabledReason: format.unavailableReason(in: doc.colorMode), width: 400, onOK: export, onCancel: { close() }) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                ChromaMenuPicker(label: "Format", selection: $format) {
                    ForEach(ExportFormat.allCases.filter { $0.unavailableReason(in: doc.colorMode) == nil }) { Text($0.displayName).tag($0) }
                }
                NumericSliderRow(label: "Quality", value: $quality, range: 0...100, unit: "%")
                    .disabled(because: format.supportsQuality ? nil : "\(format.displayName) has no quality setting.")
                NumericSliderRow(label: "Scale", value: $scale, range: 1...400, unit: "%", scale: .power(1.5))
                    .disabled(because: format.scaleReason(in: doc.colorMode))
                if format == .exr {
                    Toggle("Half float (16 bits per channel)", isOn: Binding(get: { depth.isSixteenBit }, set: { exrHalf = $0 }))
                        .toggleStyle(.chroma)
                        .help("Turn off to export full float (32 bits per channel).")
                } else {
                    Toggle("16 bits per channel", isOn: Binding(get: { depth.isSixteenBit }, set: { sixteenBit = $0 }))
                        .toggleStyle(.chroma)
                        .disabled(because: depth.fixedReason)
                }
                if format == .tiff {
                    ChromaMenuPicker(label: "TIFF compression",
                                     selection: Binding(get: { session.app.preferences.tiffCompression },
                                                        set: { session.app.preferences.tiffCompression = $0 })) {
                        ForEach(TIFFCompression.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .help("Choose how TIFF pixel data is stored. LZW and ZIP preserve all sample values.")
                }
                Toggle(format.isHDR ? "Include RGB chromaticities" : "Embed color profile",
                       isOn: Binding(get: { profileReason != nil || embedProfile }, set: { embedProfile = $0 }))
                    .toggleStyle(.chroma)
                    .disabled(because: profileReason)
                FactRow(label: "Output", value: format.isLayered ? "\(doc.size.width) × \(doc.size.height) px, with layers"
                                                                  : "\(w) × \(h) px")
                if !format.supportsTransparency {
                    let help = "\(format.displayName) has no transparency. Transparent areas export over white."
                    Text(help).font(Theme.textLabel).foregroundStyle(Theme.muted).help(help)
                }
                if let error { InlineError(text: error) }
            }
        }
        .onAppear {
            if exact {
                if format == .png { format = session.quickPNGReason == nil ? .png : .chroma }
                sixteenBit = true
            } else if doc.colorMode == .cmyk {
                format = .tiff
                sixteenBit = doc.bitDepth == .sixteen
            }
        }
        .disabled(isExporting)
        .interactiveDismissDisabled(isExporting)
        .onChange(of: format) { _, _ in error = nil }
    }

    private func export() {
        let snapshot = session.snapshot
        if let reason = format.unavailableReason(in: snapshot.colorMode) {
            error = reason
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(session.displayName).\(format.fileExtension)"
        if let t = format == .chroma ? DocumentIO.chromaType : UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [t]
        }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var opts = ExportOptions()
        opts.quality = quality / 100
        opts.scale = format.scaleReason(in: snapshot.colorMode) == nil ? scale / 100 : 1
        opts.tiffCompression = session.app.preferences.tiffCompression
        opts.sixteenBit = ExportDepth(format, depth: snapshot.bitDepth, requested: sixteenBit).isSixteenBit
        if format == .exr { opts.exrPrecision = (exrHalf ?? (snapshot.bitDepth != .thirtyTwo)) ? .half : .full }
        opts.embedColorProfile = embedProfile || format.profileReason(in: snapshot.colorMode) != nil
        opts.labConversion = session.app.colorSettings.conversion
        let format = self.format
        let options = opts
        isExporting = true
        error = nil
        session.showMessage("Exporting “\(url.lastPathComponent)”…")
        session.afterPendingToolEdits {
            let doc = session.document
            Task {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try DocumentActions.exportDocument(doc, format: format, options: options, to: url) }
                }.value
                isExporting = false
                switch result {
                case .success:
                    session.showMessage("Exported “\(url.lastPathComponent)”")
                    close()
                case .failure(let failure):
                    session.showMessage("Couldn't export “\(url.lastPathComponent)”")
                    error = failure.localizedDescription
                }
            }
        }
    }
}

// MARK: - Keyboard Shortcuts

struct ShortcutEntry: Identifiable, Hashable {
    var id: String { section + name }
    var section: String
    var name: String
    var keys: String
}

enum ShortcutCatalog {
    static let menus: [ShortcutEntry] = [
        ("Chroma", "Settings", "⌘,"),
        ("File", "New", "⌘N"), ("File", "Open", "⌘O"), ("File", "Save", "⌘S"), ("File", "Save As", "⇧⌘S"),
        ("File", "Export", "⌥⇧⌘W"), ("File", "Page Setup", "⇧⌘P"), ("File", "Print", "⌘P"), ("File", "Close", "⌘W"),
        ("Edit", "Undo", "⌘Z"), ("Edit", "Redo", "⇧⌘Z"), ("Edit", "Cut", "⌘X"), ("Edit", "Copy", "⌘C"),
        ("Edit", "Copy Merged", "⇧⌘C"), ("Edit", "Paste", "⌘V"), ("Edit", "Fill", "⇧F5"),
        ("Edit", "Free Transform", "⌘T"), ("Edit", "Transform Again", "⇧⌘T"), ("Edit", "Color Settings", "⇧⌘K"),
        ("Image", "Levels", "⌘L"), ("Image", "Curves", "⌘M"), ("Image", "Hue/Saturation", "⌘U"),
        ("Image", "Color Balance", "⌘B"), ("Image", "Black & White", "⌥⇧⌘B"), ("Image", "Invert", "⌘I"),
        ("Image", "Desaturate", "⇧⌘U"), ("Image", "Image Size", "⌥⌘I"), ("Image", "Canvas Size", "⌥⌘C"),
        ("Layer", "New Layer", "⇧⌘N"), ("Layer", "Layer via Copy", "⌘J"), ("Layer", "Layer via Cut", "⇧⌘J"),
        ("Layer", "Group Layers", "⌘G"), ("Layer", "Ungroup Layers", "⇧⌘G"), ("Layer", "Create Clipping Mask", "⌥⌘G"),
        ("Layer", "Bring Forward", "⌘]"), ("Layer", "Send Backward", "⌘["), ("Layer", "Merge Down", "⌘E"),
        ("Layer", "Merge Visible", "⇧⌘E"),
        ("Select", "All", "⌘A"), ("Select", "Deselect", "⌘D"), ("Select", "Inverse", "⇧⌘I"), ("Select", "Select and Mask…", "⌥⌘R"), ("Select", "Feather", "⇧F6"),
        ("View", "Zoom In", "⌘+"), ("View", "Zoom Out", "⌘−"), ("View", "Fit on Screen", "⌘0"), ("View", "Actual Pixels", "⌘1"),
        ("View", "Extras", "⌘H"), ("Chroma", "Hide Chroma", "⌃⌘H"),
        ("Colors", "Swap colors", "X"), ("Colors", "Default colors", "D"),
        ("Brush", "Smaller / larger brush", "[ / ]"), ("Brush", "Opacity 10–100%", "1 … 0"),
        ("Layers panel", "Move selection", "↑ / ↓"), ("Layers panel", "Move layer", "⌘↑ / ⌘↓"),
        ("Layers panel", "Rename", "Return"), ("Layers panel", "Show or hide", "Space"),
        ("Layers panel", "Show only this layer", "⌥-click eye"), ("Layers panel", "Select layer pixels", "⌘-click thumbnail"),
    ].map { ShortcutEntry(section: $0.0, name: $0.1, keys: $0.2) }

    /// The built tools in palette order.
    static var tools: [ShortcutEntry] {
        ToolPalette.clusters.joined().flatMap(\.tools).filter(\.isBuilt).map {
            let group = $0.group.tools.filter(\.isBuilt)
            let key = String($0.shortcut).uppercased()
            return ShortcutEntry(section: "Tools", name: $0.displayName, keys: group.count > 1 ? "\(key) (⇧\(key) cycles)" : key)
        }
    }
}

struct KeyboardShortcutsDialog: View {
    @State private var query = ""
    var body: some View {
        let all = ShortcutCatalog.tools + ShortcutCatalog.menus
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = q.isEmpty ? all : all.filter { $0.name.lowercased().contains(q) || $0.section.lowercased().contains(q) || $0.keys.lowercased().contains(q) }
        let sections = shown.reduce(into: [String]()) { if !$0.contains($1.section) { $0.append($1.section) } }
        InfoDialogFrame(title: "Keyboard Shortcuts", width: 460) {
            HStack(spacing: Theme.space2) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Search shortcuts", text: $query).textFieldStyle(.plain).font(Theme.textBody)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ChromaIconButtonStyle(size: 22)).foregroundStyle(Theme.muted)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Theme.space3)
            .frame(height: 32)
            .background(Capsule().fill(Theme.stage))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.space4) {
                    ForEach(sections, id: \.self) { s in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(s).font(Theme.textHeading).padding(.bottom, Theme.space1)
                            ForEach(shown.filter { $0.section == s }) { e in
                                HStack {
                                    Text(e.name).font(Theme.textBody).foregroundStyle(Theme.fg)
                                    Spacer()
                                    Text(e.keys).font(Theme.textData).foregroundStyle(Theme.muted)
                                }
                                .frame(height: Theme.rowHeight)
                                .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    if shown.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.space2) {
                            EmptyNote(text: "No shortcuts match “\(query)”.")
                            Button("Clear search") { query = "" }.buttonStyle(ChromaButtonStyle())
                        }
                    }
                }
            }
            .frame(height: 380)
        }
    }
}

// MARK: - About

struct AboutDialog: View {
    var body: some View {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        InfoDialogFrame(title: "About Chroma", width: 340) {
            HStack(spacing: Theme.space3) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.space1) {
                    Text("Chroma").font(Theme.textTitle)
                    Text("Version \(version)" + (build.map { " (\($0))" } ?? "")).font(Theme.textData).foregroundStyle(Theme.muted)
                    Text("An image editor made for Apple silicon.").font(Theme.textBody).foregroundStyle(Theme.fg)
                }
            }
        }
    }
}
