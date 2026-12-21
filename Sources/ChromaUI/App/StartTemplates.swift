// A shortcut to File ▸ New, using the same templates and the same creation checks.
import ChromaCore
import SwiftUI

struct StartTemplate: Identifiable {
    let category: TemplateCategory
    let template: DocumentTemplate
    var id: UUID { template.id }
    var isSaved: Bool { category == .saved }

    /// Keep room for common sizes even when there are many saved templates.
    static func quickStart(saved: [DocumentTemplate]) -> [Self] {
        let sizes: [(TemplateCategory, String)] = [
            (.web, "Full HD"), (.social, "Square Post"), (.print, "Letter"), (.social, "Story / Reel"),
            (.video, "4K UHD"), (.print, "A4"), (.art, "Texture 2K")
        ]
        return saved.prefix(2).map { Self(category: .saved, template: $0) } + sizes.compactMap { category, name in
            category.builtIns.first { $0.name == name }.map { Self(category: category, template: $0) }
        }
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || category.title.localizedStandardContains(term)
            || template.name.localizedStandardContains(term) || template.detail.localizedStandardContains(term)
    }
}

struct QuickStart: View {
    let width: CGFloat
    let browse: () -> Void
    let choose: (StartTemplate) -> Void

    var body: some View {
        let count = max(3, min(7, Int((width + Theme.space3) / 202)))
        let items = StartTemplate.quickStart(saved: DocumentTemplates.shared.saved)
        VStack(spacing: Theme.space3) {
            HStack {
                Text("Quick start").font(Theme.textLargeTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: browse) {
                    HStack(spacing: Theme.space1) {
                        Text("All templates")
                        Image(systemName: "chevron.right")
                    }
                    .font(Theme.textHeading).foregroundStyle(Theme.accent)
                    .frame(minHeight: Theme.hitMin).contentShape(Rectangle())
                }
                .buttonStyle(TileButtonStyle())
            }
            HStack(spacing: Theme.space3) {
                ForEach(items.prefix(count)) { item in
                    StartTemplateButton(item: item, choose: choose)
                }
            }
        }
    }
}

struct StartTemplates: View {
    let choose: (StartTemplate) -> Void
    @State private var query = ""
    private let templates = DocumentTemplates.shared

    var body: some View {
        let groups = TemplateCategory.allCases.compactMap { category -> (category: TemplateCategory, items: [StartTemplate])? in
            let source = category == .saved ? templates.saved : category.builtIns
            let items = source.map { StartTemplate(category: category, template: $0) }.filter { $0.matches(query) }
            return items.isEmpty ? nil : (category, items)
        }
        VStack(alignment: .leading, spacing: Theme.space5) {
            HStack(spacing: Theme.space4) {
                Text("Templates").font(Theme.textLargeTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                StartSearch(title: "Search templates", query: $query)
            }
            if groups.isEmpty {
                StartNoResults(query: $query)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.space5) {
                        ForEach(groups, id: \.category) { group in
                            VStack(alignment: .leading, spacing: Theme.space3) {
                                Label(group.category.title, systemImage: group.category.symbol)
                                    .font(Theme.textTitle).accessibilityAddTraits(.isHeader)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: Theme.space3)],
                                          spacing: Theme.space3) {
                                    ForEach(group.items) { item in
                                        StartTemplateButton(item: item, showsResolution: true, choose: choose)
                                    }
                                }
                            }
                        }
                    }
                    .padding(Theme.space1)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct StartTemplateButton: View {
    let item: StartTemplate
    var showsResolution = false
    let choose: (StartTemplate) -> Void
    @State private var hovering = false

    var body: some View {
        let t = item.template
        Button { choose(item) } label: {
            TemplateCard(item: item, detail: showsResolution ? t.resolutionSummary : nil, isHovered: hovering)
        }
        .buttonStyle(TileButtonStyle())
        .onHover { hovering = $0 }
        .help("New Document from \(t.name) · \(t.detail)")
        .accessibilityLabel("New Document from \(t.name), \(t.detail)")
    }
}

/// A template's picture, name and size. The Start window and File ▸ New draw templates the same way.
struct TemplateCard: View {
    let item: StartTemplate
    /// A third line, such as the resolution.
    var detail: String?
    var isHovered = false
    var isSelected = false

    var body: some View {
        let t = item.template
        let shape = RoundedRectangle(cornerRadius: Theme.radiusBox)
        HStack(spacing: Theme.space3) {
            Group {
                if item.isSaved {
                    PageGlyph(width: t.width, height: t.height, fill: t.background, customColor: t.customBackground,
                              colors: InterfaceColors.newDocument(mode: t.colorMode, depth: t.bitDepth, profile: t.workingProfile))
                } else {
                    CanvasIllustration(category: item.category, aspect: CGFloat(t.width) / CGFloat(t.height))
                }
            }
            .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: Theme.space1) {
                Text(t.name).font(Theme.textHeading).foregroundStyle(Theme.fg).minimumScaleFactor(0.9)
                Text(t.sizeSummary).font(Theme.textData)
                if let detail { Text(detail).font(Theme.textLabel) }
            }
            // Muted text is too faint on the selection tint in dark.
            .foregroundStyle(isSelected ? Theme.fg.opacity(0.8) : Theme.muted)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.space3)
        .background(isSelected ? Theme.selectedTint : .clear, in: shape)
        .background(Theme.surface, in: shape)
        .overlay(shape.strokeBorder(isSelected || isHovered ? Theme.accent : Theme.line, lineWidth: isSelected ? 2 : 1))
        .contentShape(shape)
    }
}

/// A saved template's proportions, filled with its background.
private struct PageGlyph: View {
    let width: Int
    let height: Int
    let fill: NewDocumentBackground
    let customColor: RGBA
    /// The template's mode and profile, which give `customColor` its meaning.
    let colors: InterfaceColors

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSmall)
        CanvasFill(background: fill, custom: customColor, colors: colors, cell: 5)
            .aspectRatio(CGFloat(max(width, 1)) / CGFloat(max(height, 1)), contentMode: .fit)
            .frame(minWidth: 4, minHeight: 4)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// A miniature landscape cropped to the actual canvas proportions. These colors belong to the illustration.
private struct CanvasIllustration: View {
    let category: TemplateCategory
    let aspect: CGFloat

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let sky = Gradient(colors: [palette.0, palette.1])
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(sky, startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            let d = min(w, h) * 0.28
            context.fill(Path(ellipseIn: CGRect(x: w * 0.62 - d / 2, y: h * 0.16, width: d, height: d)),
                         with: .color(.white.opacity(0.94)))
            for i in 0...1 {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: h * (i == 0 ? 0.47 : 0.87)))
                p.addCurve(to: CGPoint(x: w, y: h * (i == 0 ? 0.84 : 0.44)),
                           control1: CGPoint(x: w * 0.42, y: h * (i == 0 ? 0.28 : 0.86)),
                           control2: CGPoint(x: w * 0.67, y: h * (i == 0 ? 0.93 : 0.38)))
                p.addLine(to: CGPoint(x: w, y: h))
                p.addLine(to: CGPoint(x: 0, y: h))
                context.fill(p, with: .color(i == 0 ? .white.opacity(0.48) : palette.0))
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .accessibilityHidden(true)
    }

    private var palette: (Color, Color) {
        switch category {
        case .web: (.init(red: 0.12, green: 0.33, blue: 0.84), .init(red: 0.31, green: 0.89, blue: 0.99))
        case .print, .photo: (.init(red: 0.02, green: 0.51, blue: 0.54), .init(red: 0.59, green: 0.94, blue: 0.63))
        case .social where aspect < 1, .art: (.init(red: 0.54, green: 0.22, blue: 0.8), .init(red: 1, green: 0.61, blue: 0.86))
        case .video, .mobile: (.init(red: 0.24, green: 0.23, blue: 0.72), .init(red: 0.65, green: 0.68, blue: 1))
        default: (.init(red: 0.89, green: 0.22, blue: 0.28), .init(red: 1, green: 0.78, blue: 0.31))
        }
    }
}
