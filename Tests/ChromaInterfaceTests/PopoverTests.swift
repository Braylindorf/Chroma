import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite struct PopoverTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func placementPrefersRequestedEdgeAndClampsHorizontally() {
        let size = CGSize(width: 322, height: 360)
        // Top-left anchor: opens cleanly below, aligned to anchor leading edge.
        let topLeft = CGRect(x: 40, y: 830, width: 28, height: 28)
        let below = PopoverPlacement.frame(for: size, relativeTo: topLeft, edge: .bottom, in: screen)
        #expect(below.minX == topLeft.minX)
        #expect(below.maxY == topLeft.minY - PopoverPlacement.gap)
        #expect(below.size == size)

        // Top-right anchor: stays inside the right screen margin.
        let topRight = CGRect(x: 1380, y: 830, width: 28, height: 28)
        let clampedRight = PopoverPlacement.frame(for: size, relativeTo: topRight, edge: .bottom, in: screen)
        #expect(clampedRight.maxX == screen.maxX - PopoverPlacement.screenMargin)
        #expect(clampedRight.maxY == topRight.minY - PopoverPlacement.gap)
    }

    @Test func placementFlipsWhenPreferredEdgeLacksRoom() {
        let size = CGSize(width: 322, height: 360)
        // Near bottom edge asking for .bottom -> flips above.
        let nearBottom = CGRect(x: 40, y: 40, width: 28, height: 28)
        let flippedUp = PopoverPlacement.frame(for: size, relativeTo: nearBottom, edge: .bottom, in: screen)
        #expect(flippedUp.minY == nearBottom.maxY + PopoverPlacement.gap)

        // Near top edge asking for .top -> flips below.
        let nearTop = CGRect(x: 40, y: 840, width: 28, height: 28)
        let flippedDown = PopoverPlacement.frame(for: size, relativeTo: nearTop, edge: .top, in: screen)
        #expect(flippedDown.maxY == nearTop.minY - PopoverPlacement.gap)

        // Near right edge asking for .trailing -> flips left.
        let nearRight = CGRect(x: 1380, y: 500, width: 36, height: 36)
        let flippedLeft = PopoverPlacement.frame(for: size, relativeTo: nearRight, edge: .trailing, in: screen)
        #expect(flippedLeft.maxX == nearRight.minX - PopoverPlacement.gap)

        // Near left edge asking for .leading -> flips right.
        let nearLeft = CGRect(x: 10, y: 500, width: 36, height: 36)
        let flippedRight = PopoverPlacement.frame(for: size, relativeTo: nearLeft, edge: .leading, in: screen)
        #expect(flippedRight.minX == nearLeft.maxX + PopoverPlacement.gap)
    }

    @Test func trailingPlacementClampsVerticallyForBottomLeftToolRail() {
        let size = CGSize(width: 240, height: 220)
        // Left tool palette slot near bottom-left of window.
        let railSlot = CGRect(x: 12, y: 120, width: 36, height: 36)
        let frame = PopoverPlacement.frame(for: size, relativeTo: railSlot, edge: .trailing, in: screen)
        #expect(frame.minX == railSlot.maxX + PopoverPlacement.gap)
        #expect(frame.minY == screen.minY + PopoverPlacement.screenMargin)
        #expect(frame.maxY <= screen.maxY - PopoverPlacement.screenMargin)
    }

    @Test func anchoredPopoverOpensResizesAndDismissesCleanly() async throws {
        struct Host: View {
            @State var open = false
            @State var tall = false
            let onReady: (_ setOpen: @escaping (Bool) -> Void, _ setTall: @escaping (Bool) -> Void) -> Void
            var body: some View {
                Color.clear
                    .frame(width: 28, height: 28)
                    .chromaPopover(isPresented: $open, edge: .trailing) {
                        Text(tall ? "Tall" : "Short")
                            .frame(width: Theme.panelWidth, height: tall ? 300 : 52)
                    }
                    .onAppear {
                        onReady({ open = $0 }, { tall = $0 })
                    }
            }
        }

        var setOpen: ((Bool) -> Void)?
        var setTall: ((Bool) -> Void)?
        let window = NSWindow(contentRect: CGRect(x: 100, y: 200, width: 400, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: Host { openFn, tallFn in
            setOpen = openFn
            setTall = tallFn
        })
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        #expect(await Self.waitUntil(hosting) { setOpen != nil && setTall != nil })
        setOpen?(true)
        #expect(await Self.waitUntil(hosting) { window.childWindows?.first != nil })

        let popup = try #require(window.childWindows?.first)
        #expect(await Self.waitUntil(hosting) { popup.isVisible && abs(popup.frame.height - 52) <= 2 })
        #expect(popup.isVisible)
        #expect(popup.frame.width == Theme.panelWidth)
        #expect(abs(popup.frame.height - 52) <= 2)

        setTall?(true)
        #expect(await Self.waitUntil(hosting) { abs(popup.frame.height - 300) <= 2 })
        #expect(abs(popup.frame.height - 300) <= 2)

        // Pressing Escape (cancelOperation) closes the popup and clears the child window.
        popup.cancelOperation(nil)
        #expect(await Self.waitUntil(hosting) { (window.childWindows ?? []).isEmpty })
        #expect((window.childWindows ?? []).isEmpty)
    }

    @Test func toolFlyoutPopupRendersAndAvoidsStrayFocus() async throws {
        let app = AppModel()
        app.openWindow = nil
        var doc = Document(size: IntSize(width: 64, height: 48), background: .white)
        doc.layers.append(Layer.pixels("Paint"))
        doc.setActiveLayer(doc.layers[1].id)
        let session = EditorSession(document: doc, name: "Flyout", app: app)

        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name))

            let window = NSWindow(contentRect: CGRect(x: 120, y: 200, width: 420, height: 460),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance

            var openPopup: ((Bool) -> Void)?
            struct Trigger: View {
                @State var open = false
                let onReady: (@escaping (Bool) -> Void) -> Void
                var body: some View {
                    Color.clear
                        .frame(width: Theme.toolButton, height: Theme.toolButton)
                        .chromaPopover(isPresented: $open, edge: .trailing) {
                            ToolFlyout(tools: ToolID.Group.marquee.tools) { _ in open = false }
                        }
                        .onAppear { onReady { open = $0 } }
                }
            }

            let host = NSHostingView(rootView: Trigger { openPopup = $0 }.environment(session).environment(app))
            host.appearance = appearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.orderFront(nil)
            defer { window.orderOut(nil) }

            #expect(await Self.waitUntil(host) { openPopup != nil })
            openPopup?(true)
            #expect(await Self.waitUntil(host) {
                guard let popup = window.childWindows?.first else { return false }
                return popup.isVisible && popup.frame.width >= 220
            })

            let popup = try #require(window.childWindows?.first)
            #expect(popup.isVisible)
            #expect(popup.frame.width >= 220)
            #expect(popup.hasShadow)
            #expect(!popup.isOpaque)
            #expect(popup.firstResponder === popup || popup.firstResponder == nil)

            openPopup?(false)
            #expect(await Self.waitUntil(host) { (window.childWindows ?? []).isEmpty })
            #expect((window.childWindows ?? []).isEmpty)
        }
    }

    @Test func nestedPopoversMaintainParentChildWindowHierarchy() async throws {
        struct NestedHost: View {
            @State var outerOpen = false
            @State var innerOpen = false
            let onReady: (_ setOuter: @escaping (Bool) -> Void, _ setInner: @escaping (Bool) -> Void) -> Void

            var body: some View {
                Color.clear
                    .frame(width: 28, height: 28)
                    .chromaPopover(isPresented: $outerOpen, edge: .bottom) {
                        Color.clear
                            .frame(width: 120, height: 60)
                            .chromaPopover(isPresented: $innerOpen, edge: .trailing) {
                                Text("Inner").frame(width: 100, height: 40)
                            }
                    }
                    .onAppear {
                        onReady({ outerOpen = $0 }, { innerOpen = $0 })
                    }
            }
        }

        var setOuter: ((Bool) -> Void)?
        var setInner: ((Bool) -> Void)?
        let window = NSWindow(contentRect: CGRect(x: 100, y: 200, width: 400, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: NestedHost { o, i in setOuter = o; setInner = i })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        #expect(await Self.waitUntil(host) { setOuter != nil && setInner != nil })
        setOuter?(true)
        #expect(await Self.waitUntil(host) { window.childWindows?.first != nil })
        let outerPanel = try #require(window.childWindows?.first)

        setInner?(true)
        #expect(await Self.waitUntil(host) { outerPanel.childWindows?.first?.isVisible == true })
        let innerPanel = try #require(outerPanel.childWindows?.first)
        #expect(innerPanel.isVisible)

        // Pressing Escape on the inner popup closes only the inner popup; outer stays open.
        innerPanel.cancelOperation(nil)
        #expect(await Self.waitUntil(host) { (outerPanel.childWindows ?? []).isEmpty })
        #expect((outerPanel.childWindows ?? []).isEmpty)
        #expect(outerPanel.isVisible)

        // Pressing Escape on the outer popup closes it too.
        outerPanel.cancelOperation(nil)
        #expect(await Self.waitUntil(host) { (window.childWindows ?? []).isEmpty })
        #expect((window.childWindows ?? []).isEmpty)
    }

    private static func waitUntil(_ host: NSView, timeout: TimeInterval = 2.0, _ ready: () -> Bool) async -> Bool {
        settleHost(host, sleep: 0)
        if ready() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while !ready() {
            guard Date() < deadline else { return ready() }
            settleHost(host, sleep: 0.002)
            await Task.yield()
        }
        return true
    }

    @Test func iconButtonHighlightAppliesOnlyWhenUnselected() throws {
        func renderCornerRGBA(isSelected: Bool, isHighlighted: Bool) throws -> [UInt8] {
            let appearance = try #require(NSAppearance(named: .darkAqua))
            let view = Button {} label: { Color.clear.frame(width: Theme.toolButton, height: Theme.toolButton) }
                .buttonStyle(ChromaIconButtonStyle(isSelected: isSelected, size: Theme.toolButton, isHighlighted: isHighlighted))
                .background(Theme.surface)
            let host = NSHostingView(rootView: view)
            host.appearance = appearance
            host.frame = CGRect(x: 0, y: 0, width: Theme.toolButton, height: Theme.toolButton)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            appearance.performAsCurrentDrawingAppearance {
                host.cacheDisplay(in: host.bounds, to: rep)
            }
            var rgba = [UInt8](repeating: 0, count: 4)
            let mid = Int(Theme.toolButton / 2)
            let color = try #require(rep.colorAt(x: mid, y: mid)?.usingColorSpace(.sRGB))
            rgba[0] = UInt8((color.redComponent * 255).rounded())
            rgba[1] = UInt8((color.greenComponent * 255).rounded())
            rgba[2] = UInt8((color.blueComponent * 255).rounded())
            rgba[3] = UInt8((color.alphaComponent * 255).rounded())
            return rgba
        }

        let idle = try renderCornerRGBA(isSelected: false, isHighlighted: false)
        let highlighted = try renderCornerRGBA(isSelected: false, isHighlighted: true)
        let selectedIdle = try renderCornerRGBA(isSelected: true, isHighlighted: false)
        let selectedHighlighted = try renderCornerRGBA(isSelected: true, isHighlighted: true)

        #expect(highlighted != idle, "unselected tool with open flyout should show a faint highlight")
        #expect(highlighted[0] > idle[0], "dark-mode highlight should subtly brighten the surface")
        #expect(selectedHighlighted == selectedIdle, "already-selected tool highlight must stay unchanged")
    }
}
