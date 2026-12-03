// File ▸ Export and About.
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
