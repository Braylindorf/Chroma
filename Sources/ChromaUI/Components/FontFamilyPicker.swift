import AppKit
import CoreText
import SwiftUI

/// A bounded font browser shared by the Type options and the Character panel.
struct FontFamilyPicker: View {
    @Binding var fontName: String
    var width: CGFloat? = nil
    @State private var open = false
    private let catalog = FontCatalog.shared

    var body: some View {
        let family = NSFont(name: fontName, size: Theme.NS.textBody.pointSize)?.familyName ?? fontName
        Button {
            open = true
            catalog.prepare()
        } label: {
            HStack(spacing: Theme.space2) {
                Text(family).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Theme.textCaption)
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.bordered)
        .buttonSizing(.flexible)
        .frame(width: width)
        .help("Font family")
        .accessibilityLabel("Font family")
        .accessibilityValue(family)
        .onAppear { catalog.prepare() }
        .chromaPopover(isPresented: $open, animatesAppearance: false) {
            let source = FontFamily.source(of: fontName)
            FontFamilyList(catalog: catalog, selected: family, selectedSource: source) { choice in
                if choice.name != family || choice.source != source { fontName = choice.face }
                open = false
            } dismiss: {
                open = false
            }
        }
    }
}

private struct FontFamilyList: View {
    private static let height: CGFloat = 368
    private enum Focus: Hashable { case search, source }

    let catalog: FontCatalog
    let selected: String
    let selectedSource: FontFamily.Source
    let choose: (FontFamily) -> Void
    let dismiss: () -> Void

    @State private var query = ""
    @State private var source: FontFamily.Source?
    @State private var highlighted: String?
    /// What Return was pressed on before the fonts were in. A change of either calls it off.
    @State private var submitted: Submission?
    @FocusState private var focus: Focus?
    @State private var showsKeyboardFocus = false

    private struct Submission: Equatable {
        let search: String
        let source: FontFamily.Source
    }

    private var currentSource: FontFamily.Source { source ?? selectedSource }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var matchingFamilies: [FontFamily] {
        let query = search
        return (catalog.families ?? []).filter {
            $0.source == currentSource && (query.isEmpty || $0.name.localizedStandardContains(query))
        }
    }

    private func activeFamily(in rows: [FontFamily]) -> String? {
        let current = currentSource == selectedSource ? selected : nil
        return highlighted ?? (search.isEmpty ? current : rows.first?.name)
    }

    var body: some View {
        let rows = matchingFamilies
        let active = activeFamily(in: rows)
        VStack(spacing: 0) {
            HStack(spacing: Theme.space2) {
                Image(systemName: "magnifyingglass")
                    .font(Theme.textLabel)
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                TextField("Search fonts", text: $query)
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused($focus, equals: .search)
                    .onKeyPress(.downArrow) { move(1, from: active, in: rows); return .handled }
                    .onKeyPress(.upArrow) { move(-1, from: active, in: rows); return .handled }
                    .onSubmit { submit() }
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.hitMin)
            .background(Theme.stage, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(showsKeyboardFocus && focus == .search ? Theme.accent : Theme.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .padding(Theme.space2)

            sourceTabs
            Divider()
            if rows.isEmpty {
                Text(catalog.families == nil ? "Loading fonts…" : search.isEmpty ? "No installed fonts" : "No matching fonts")
                    .font(Theme.textBody)
                    .foregroundStyle(Theme.muted)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows, id: \.name) { row in
                                FontFamilyRow(family: row, isSelected: row.name == selected && row.source == selectedSource,
                                              isHighlighted: row.name == highlighted || (!search.isEmpty && row.name == active)) {
                                    choose(row)
                                }
                            }
                        }
                        .padding(Theme.space1)
                    }
                    .id(currentSource)
                    .task(id: currentSource) {
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        if currentSource == selectedSource { proxy.scrollTo(selected, anchor: .center) }
                    }
                    .onChange(of: highlighted) { _, name in if let name { proxy.scrollTo(name) } }
                    .onChange(of: query) { _, _ in
                        if let first = rows.first { proxy.scrollTo(first.name, anchor: .top) }
                    }
                }
            }
        }
        .frame(width: Theme.panelWidth - Theme.space5, height: Self.height)
        .background(FontPickerInput { showsKeyboardFocus = $0 })
        .onAppear { focus = .search }
        .onChange(of: query) { _, _ in highlighted = nil }
        .onChange(of: currentSource) { _, _ in highlighted = nil }
        .onChange(of: catalog.isReady) { _, ready in
            if ready, submitted == Submission(search: search, source: currentSource) { submit() }
        }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private func submit() {
        guard catalog.isReady else {
            submitted = Submission(search: search, source: currentSource)
            return
        }
        let rows = matchingFamilies
        let active = activeFamily(in: rows)
        if let row = rows.first(where: { $0.name == active }) { choose(row) }
    }

    private var sourceTabs: some View {
        HStack(spacing: 0) {
            sourceTab("macOS", source: .macOS)
            sourceTab("Installed", source: .installed)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.space1)
        .focusable()
        .focused($focus, equals: .source)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { source = .macOS; return .handled }
        .onKeyPress(.rightArrow) { source = .installed; return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Font source")
    }

    private func sourceTab(_ name: String, source value: FontFamily.Source) -> some View {
        let selected = value == currentSource
        return Button { source = value } label: {
            Text(name)
                .font(selected ? Theme.textTabSelected : Theme.textTab)
                .background(Text(name).font(Theme.textTabSelected).hidden())
                .foregroundStyle(selected ? Theme.fg : Theme.muted)
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.rowHeight)
        }
            .buttonStyle(DockTabStyle(isSelected: selected))
            .focusable(false)
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(showsKeyboardFocus && focus == .source && selected ? Theme.accent : .clear, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func move(_ step: Int, from active: String?, in rows: [FontFamily]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.name == active }
        let next = index.map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
        highlighted = rows[next].name
    }
}

private struct FontFamilyRow: View {
    let family: FontFamily
    let isSelected: Bool
    let isHighlighted: Bool
    let choose: () -> Void

    var body: some View {
        let preview = family.preview ?? family.name
        let font = Font.custom(family.face, fixedSize: Theme.fontPreviewSize)
        Button(action: choose) {
            HStack(spacing: Theme.space2) {
                Image(systemName: "checkmark")
                    .font(Theme.textLabel)
                    .foregroundStyle(Theme.accent)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: Theme.space4)
                    .accessibilityHidden(true)
                if preview == family.name {
                    Text(family.name).font(font).lineLimit(1)
                } else {
                    Text(family.name).font(Theme.textBody).lineLimit(1)
                    Spacer(minLength: Theme.space2)
                    Text(preview).font(font).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: Theme.rowHeight, alignment: .leading)
            .padding(.horizontal, Theme.space2)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlyoutRowStyle(isHighlighted: isHighlighted))
        .accessibilityLabel(family.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct FontPickerInput: NSViewRepresentable {
    let showKeyboardFocus: (Bool) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.showKeyboardFocus = showKeyboardFocus
    }

    final class InputView: NSView {
        var showKeyboardFocus: ((Bool) -> Void)?
        private(set) var showsKeyboardFocus = false
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) {
                [weak self] event in
                guard let self, let window, event.window === window else { return event }
                guard event.type != .keyDown || event.keyCode == 48 else { return event }
                let keyboard = event.type == .keyDown
                guard keyboard != showsKeyboardFocus else { return event }
                showsKeyboardFocus = keyboard
                showKeyboardFocus?(keyboard)
                return event
            }
        }
    }
}

@Observable
final class FontCatalog {
    static let shared = FontCatalog()
    fileprivate private(set) var families: [FontFamily]?
    var isReady: Bool { families != nil }
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var needsReload = false

    private init() {
        let name = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        for center in [NotificationCenter.default, DistributedNotificationCenter.default()] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    func prepare() {
        if families == nil, !loading { reload() }
    }

    private func reload() {
        needsReload = true
        guard !loading else { return }
        loading = true
        let size = Theme.fontPreviewSize
        Task {
            repeat {
                needsReload = false
                let catalog = await Task.detached(priority: .userInitiated) { FontFamily.available() }.value
                families = catalog
                let previews = await Task.detached(priority: .utility) {
                    catalog.map { $0.previewing(size: size) }
                }.value
                if !needsReload { families = previews }
            } while needsReload
            loading = false
        }
    }
}

nonisolated private struct FontFamily: Sendable {
    enum Source: Sendable {
        case macOS, installed

        init(url: URL?) {
            // Includes Apple supplemental fonts and macOS-managed font assets.
            self = url?.pathComponents.starts(with: ["/", "System", "Library"]) == true ? .macOS : .installed
        }
    }

    let name: String
    let face: String
    let source: Source
    var preview: String? = nil

    @MainActor static func source(of name: String) -> Source {
        guard let font = NSFont(name: name, size: Theme.NS.textBody.pointSize) else { return .macOS }
        return Source(url: font.fontDescriptor.object(forKey: .init(kCTFontURLAttribute as String)) as? URL)
    }

    static func available() -> [Self] {
        let collection = CTFontCollectionCreateFromAvailableFonts([kCTFontCollectionRemoveDuplicatesOption: true] as CFDictionary)
        let descriptors = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
        struct Key: Hashable { let name: String; let source: Source }
        var best: [Key: (face: String, italic: Bool, weight: Double)] = [:]
        for descriptor in descriptors {
            guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
                  let face = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else { continue }
            let key = Key(name: name, source: Source(url: CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL))
            let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [String: NSNumber]
            let symbols = CTFontSymbolicTraits(rawValue: traits?[kCTFontSymbolicTrait as String]?.uint32Value ?? 0)
            let italic = symbols.contains(.traitItalic)
            let weight = abs(traits?[kCTFontWeightTrait as String]?.doubleValue ?? 0)
            // Pick the nearest upright regular face for each family and source.
            if let old = best[key], (old.italic ? 1 : 0, old.weight, old.face) <= (italic ? 1 : 0, weight, face) { continue }
            best[key] = (face, italic, weight)
        }
        return best.map { key, value in Self(name: key.name, face: value.face, source: key.source) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func previewing(size: CGFloat) -> Self {
        var result = self
        result.preview = specimen(size: size)
        return result
    }

    private func specimen(size: CGFloat) -> String {
        let font = CTFontCreateWithName(face as CFString, size, nil)
        let characters = CTFontCopyCharacterSet(font) as CharacterSet
        func supports(_ text: String) -> Bool {
            !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.whitespaces.contains($0) || characters.contains($0) }
        }
        if supports(name) { return name }
        // Symbol and script-only faces need a readable family label alongside their own glyphs.
        let localized = CTFontCopyLocalizedName(font, kCTFontFamilyNameKey, nil) as String?
        let sample = (CTFontCopyLocalizedName(font, kCTFontSampleTextNameKey, nil) as String?)?
            .split(whereSeparator: \.isNewline).first.map { String($0.prefix(18)) }
        let specimens = [localized, sample, "✦★✿", "😀🍎🌈", "αβγ", "ЖДЯ", "字體", "あいう", "한글", "العربية", "अआइ",
                         "અઆઇ", "ਅਆਇ", "ಅಆಇ", "אבג", "กขค", "ሀለሐ", "ཀཁག", "123"]
        if let specimen = specimens.compactMap({ $0 }).first(where: supports) { return specimen }
        let glyphs = (0x21...0xFFFF).lazy.compactMap(Unicode.Scalar.init).filter {
            characters.contains($0) && (CharacterSet.letters.contains($0) || CharacterSet.symbols.contains($0)
                                       || $0.properties.generalCategory == .privateUse)
        }.prefix(3)
        let fallback = String(String.UnicodeScalarView(glyphs))
        return fallback.isEmpty ? name : fallback
    }
}
