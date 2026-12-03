// Context menus of the Layers list as AppKit menus, built when they open (the SwiftUI `.contextMenu` builders
// were evaluated with every row). Same items, order and enabled states as before.
import AppKit
import ChromaCore

/// A menu item that runs a closure.
nonisolated final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    @MainActor init(_ title: String, enabled: Bool = true, _ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() {
        let h = handler
        MainActor.assumeIsolated { h() }
    }
}

@MainActor
enum LayerMenus {
    private static func menu(_ items: [NSMenuItem]) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for i in items { m.addItem(i) }
        return m
    }

    /// Copy / Paste / Clear Layer Style for `layer`, selecting it first (as the SwiftUI items did).
    static func styleClipboard(_ session: EditorSession, _ layer: Layer) -> [NSMenuItem] {
        let id = layer.id
        let copied = session.app.copiedLayerStyle != nil
        let canTake = session.styleProblem(layer) == nil
        return [
            ActionMenuItem("Copy Layer Style", enabled: layer.style != nil) {
                session.selectLayer(id)
                session.copyLayerStyle()
            },
            ActionMenuItem("Paste Layer Style", enabled: copied && canTake) {
                if !session.document.selectedLayerIDs.contains(id) { session.selectLayer(id) }
                session.pasteLayerStyle()
            },
            ActionMenuItem("Clear Layer Style", enabled: layer.style != nil) {
                if !session.document.selectedLayerIDs.contains(id) { session.selectLayer(id) }
                session.clearLayerStyle()
            },
        ]
    }

    /// A layer row's menu.
    static func layer(_ row: LayerRowModel, session: EditorSession, rename: @escaping @MainActor () -> Void) -> NSMenu {
        let layer = row.layer
        let id = layer.id
        var items: [NSMenuItem] = [
            ActionMenuItem("Rename…", rename),
            ActionMenuItem("Duplicate Layer") { session.selectLayer(id); session.duplicateActiveLayer() },
            ActionMenuItem("Delete Layer") {
                // Drop a pending transform of this layer before selecting it would apply it.
                session.afterPendingToolEdits(removing: [id]) {
                    session.selectLayer(id)
                    session.deleteSelectedLayers()
                }
            },
            .separator(),
        ]
        if layer.kind == .pixels || layer.raster != nil {
            items.append(ActionMenuItem("Select Pixels") { session.selectLayerPixels(id) })
        }
        if [.text, .shape, .solidColor].contains(layer.kind)
            || (layer.raster?.surface.format == .rgba16u && layer.style?.hasVisibleEffects == true) {
            items.append(ActionMenuItem("Rasterize Layer", enabled: EditorSession.rasterizeReason(layer, in: session.snapshot) == nil) {
                session.rasterizeLayer(id)
            })
        }
        items.append(ActionMenuItem(layer.locks.isEmpty ? "Lock Layer" : "Unlock Layer") {
            session.setLocks(id, layer.locks.isEmpty ? .all : [])
        })
        items.append(ActionMenuItem("Blending Options…") { session.openLayerStyle(id) })
        items += styleClipboard(session, layer)
        items.append(.separator())
        if let m = layer.mask {
            items.append(ActionMenuItem(m.isEnabled ? "Disable Layer Mask" : "Enable Layer Mask") { session.setMaskEnabled(id, !m.isEnabled) })
            items.append(ActionMenuItem("Invert Layer Mask") { session.invertMask(id) })
            if layer.kind == .pixels { items.append(ActionMenuItem("Apply Layer Mask") { session.applyMask(id) }) }
            items.append(ActionMenuItem("Delete Layer Mask") { session.deleteMask(id) })
        } else {
            items.append(ActionMenuItem("Add Layer Mask") {
                session.addMask(id, session.document.selection == nil ? .revealAll : .revealSelection)
            })
        }
        let clipReason = EditorSession.clippingMaskUnavailableReason(in: session.document, for: id)
        let clip = ActionMenuItem(layer.isClippingMask ? "Release Clipping Mask" : "Create Clipping Mask",
                                  enabled: clipReason == nil) { session.toggleClippingMask(id) }
        clip.toolTip = clipReason
        items.append(clip)
        items.append(.separator())
        items.append(ActionMenuItem("Bring Forward") { session.moveLayer(id, by: 1) })
        items.append(ActionMenuItem("Send Backward") { session.moveLayer(id, by: -1) })
        if row.state.parentID != nil {
            items.append(ActionMenuItem("Move Out of Group") {
                let doc = session.document
                guard let parent = doc.parentID(of: id) else { return }
                let idx = doc.siblings(of: parent).map { $0.index + 1 } ?? 0
                session.moveLayer(id, toParent: doc.parentID(of: parent), index: idx)
            })
        }
        items.append(.separator())
        items.append(ActionMenuItem("Merge Down") { session.selectLayer(id); session.mergeDown() })
        items.append(ActionMenuItem("Group Layers") { session.groupSelectedLayers() })
        if layer.isGroup { items.append(ActionMenuItem("Ungroup Layers") { session.ungroup(id) }) }
        return menu(items)
    }

    /// The "Effects" row's menu (the style's master switch).
    static func effects(_ row: LayerRowModel, session: EditorSession) -> NSMenu? {
        guard let style = row.state.style else { return nil }
        let id = row.id
        return menu([
            ActionMenuItem("Edit Layer Style…") { session.openLayerStyle(id, page: firstEffectPage(style)) },
            ActionMenuItem(style.isEnabled ? "Hide Effects" : "Show Effects") { session.setLayerEffectsEnabled(id, !style.isEnabled) },
            .separator(),
        ] + styleClipboard(session, row.layer))
    }

    /// One effect row's menu.
    static func effect(_ k: LayerEffectKind, _ row: LayerRowModel, session: EditorSession) -> NSMenu? {
        guard let style = row.state.style else { return nil }
        let id = row.id
        let on = k.isEnabled(in: style)
        return menu([
            ActionMenuItem("Edit \(k.displayName)…") { session.openLayerStyle(id, page: .effect(k)) },
            ActionMenuItem(on ? "Hide \(k.displayName)" : "Show \(k.displayName)") { session.setEffectEnabled(id, k, !on) },
            .separator(),
            ActionMenuItem("Delete \(k.displayName)") { session.deleteEffect(id, k) },
        ])
    }
}
