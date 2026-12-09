import AppKit
import ChromaIO
import SwiftUI

enum RasterPageChoice: Equatable, Sendable {
    case selected(Int)
    case layers
}

@Observable
final class RasterPagesDialogState {
    var selection: Int? = 0
    private(set) var isClosed = false
    private var completion: ((RasterPageChoice?) -> Void)?

    init(completion: @escaping (RasterPageChoice?) -> Void) { self.completion = completion }

    func finish(_ choice: RasterPageChoice?) {
        guard !isClosed else { return }
        isClosed = true
        let reply = completion
        completion = nil
        reply?(choice)
    }
}

struct RasterPagesDialog: View {
    private static let thumbnailWidth: CGFloat = 56
    private static let thumbnailHeight: CGFloat = 42
    private let inventory: RasterPages
    private let thumbnails: RasterPages.Thumbnails
    private let allUnavailable: String?
    @Bindable var state: RasterPagesDialogState
    @FocusState private var browsing: Bool

    init(inventory: RasterPages, state: RasterPagesDialogState) {
        self.inventory = inventory
        self.state = state
        thumbnails = RasterPages.Thumbnails(inventory)
        do {
            _ = try inventory.layerCanvasSize()
            allUnavailable = nil
        } catch { allUnavailable = error.localizedDescription }
    }

    var body: some View {
        DialogFrame(title: inventory.url.lastPathComponent, okTitle: "Open Selected",
                    okHelp: "Open the selected picture.", cancelHelp: "Close without opening this file.",
                    okDisabledReason: state.selection == nil ? "Select a picture to open." : nil, width: 480,
                    onOK: openSelected, onCancel: { state.finish(nil) }) {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(inventory.pages) { page in
                            let name = inventory.name(for: page.id)
                            let dimensions = "\(page.size.width) × \(page.size.height)"
                            Button {
                                state.selection = page.id
                                browsing = true
                            } label: {
                                HStack(spacing: Theme.space3) {
                                    Thumbnail(index: page.id, source: thumbnails, state: state)
                                    Text(name).font(Theme.textLabel)
                                    Spacer()
                                    Text(dimensions).font(Theme.textData).foregroundStyle(Theme.muted)
                                }
                                .padding(.horizontal, Theme.space2)
                                .frame(minHeight: 44)
                                .background(state.selection == page.id ? Theme.selectedTint : Color.clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(name)
                            .accessibilityValue("\(dimensions) pixels")
                            .accessibilityAddTraits(state.selection == page.id ? .isSelected : [])
                            .help("Select \(name.lowercased()) to open.")
                            .id(page.id)
                        }
                    }
                }
                .background(Theme.stage)
                .frame(height: 250)
                .accessibilityLabel(inventory.isAnimated ? "Frames" : "Pages")
                .help("Choose a picture to open.")
                .focusable()
                .focused($browsing)
                .defaultFocus($browsing, true)
                .onAppear { browsing = true }
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    let offset = press.key == .upArrow ? -1 : 1
                    let index = min(max(0, (state.selection ?? 0) + offset), inventory.pages.count - 1)
                    state.selection = index
                    scroll.scrollTo(index)
                    return .handled
                }
                .onKeyPress(.escape) {
                    state.finish(nil)
                    return .handled
                }
                .onKeyPress(.return) {
                    guard state.selection != nil else { return .ignored }
                    openSelected()
                    return .handled
                }
            }
        } accessory: {
            Button("Open All as Layers") {
                guard allUnavailable == nil else { return }
                state.finish(.layers)
            }
            .buttonStyle(ChromaButtonStyle(.secondary))
            .help(allUnavailable ?? "Open every picture in a separate layer.")
            .disabled(because: allUnavailable)
        }
        .onDisappear { Task { await thumbnails.close() } }
    }

    private func openSelected() {
        if let index = state.selection, inventory.pages.indices.contains(index) { state.finish(.selected(index)) }
    }

    private struct Thumbnail: View {
        let index: Int
        let source: RasterPages.Thumbnails
        let state: RasterPagesDialogState
        @State private var visible = false
        @State private var image: CGImage?

        var body: some View {
            Group {
                if let image {
                    Image(decorative: image, scale: 2).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(Theme.muted)
                }
            }
            .frame(width: thumbnailWidth, height: thumbnailHeight)
            .accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .task(id: visible && !state.isClosed) {
                guard visible, !state.isClosed else { image = nil; return }
                let preview = await source.image(index, maxPixels: Int(thumbnailWidth * 2))
                guard !Task.isCancelled, visible, !state.isClosed else { return }
                image = preview
            }
        }
    }

    /// Retains standalone multipicture pickers until they close so ARC does not drop them when there is no parent window.
    private final class StandalonePanel: NSObject, NSWindowDelegate {
        let panel: NSPanel
        private let onClose: () -> Void

        init(panel: NSPanel, onClose: @escaping () -> Void) {
            self.panel = panel
            self.onClose = onClose
            super.init()
            panel.delegate = self
        }

        func windowWillClose(_ notification: Notification) {
            onClose()
        }
    }

    private static var standalonePanels: [ObjectIdentifier: StandalonePanel] = [:]

    static func present(_ inventory: RasterPages, completion: @escaping (RasterPageChoice?) -> Void) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = inventory.isAnimated ? "Open Frames" : "Open Pages"
        panel.tabbingMode = .disallowed
        panel.isReleasedWhenClosed = false
        let parent = NSApp.keyWindow.flatMap { $0.attachedSheet == nil && !$0.isSheet ? $0 : nil }
        let key = ObjectIdentifier(panel)
        var choice: RasterPageChoice?
        var completed = false
        let finish: (RasterPageChoice?) -> Void = { result in
            guard !completed else { return }
            completed = true
            standalonePanels.removeValue(forKey: key)
            completion(result)
        }
        let state = RasterPagesDialogState { [weak panel, weak parent] result in
            guard let panel else { return }
            choice = result
            if let parent {
                parent.endSheet(panel)
            } else {
                panel.close()
                finish(result)
            }
        }
        let host = NSHostingController(rootView: RasterPagesDialog(inventory: inventory, state: state))
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        if let parent {
            parent.beginSheet(panel) { _ in
                panel.close()
                finish(choice)
            }
        } else {
            standalonePanels[key] = StandalonePanel(panel: panel) { finish(choice) }
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }
}
