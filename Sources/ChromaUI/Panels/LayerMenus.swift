// Context menus of the Layers list as AppKit menus, built when they open so rows do no menu work.
//
// Each item acts on the row it was opened on. Group, Delete and the Paste and Clear Layer Style items act on the whole
// layer selection when the row is part of it, and say how many layers they change. `EditorSession.Availability` decides
// what is enabled and why not, for the menus and the commands alike.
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

    /// Disabled, with the reason as its help tag, unless `reason` is nil.
    @MainActor convenience init(_ title: String, unless reason: String?, _ handler: @escaping @MainActor () -> Void) {
        self.init(title, enabled: reason == nil, handler)
        toolTip = reason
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

    /// The layers a command that takes several acts on: the selection when the row is part of it, else that row alone.
    private static func targets(_ id: LayerID, _ doc: ChromaDocument) -> Set<LayerID> {
        doc.selectedLayerIDs.contains(id) ? doc.selectedLayerIDs.filter { doc.layer($0) != nil } : [id]
    }

    /// Copy / Paste / Clear Layer Style for the row's layer. Choosing one selects a row outside the selection.
    static func styleClipboard(_ session: EditorSession, _ id: LayerID) -> [NSMenuItem] {
        let a = session.availability
        let targets = targets(id, session.document)
        let taking = a.styleTargets(targets).count, styled = a.styledLayers(targets).count
        func focus() { if !session.document.selectedLayerIDs.contains(id) { session.selectLayer(id) } }
        return [
            ActionMenuItem("Copy Layer Style", unless: a.copyStyle(from: id)) { focus(); session.copyLayerStyle(from: id) },
            ActionMenuItem(taking > 1 ? "Paste Layer Style to \(taking) Layers" : "Paste Layer Style", unless: a.pasteStyle(to: targets)) {
                focus()
                session.pasteLayerStyle(to: targets)
            },
            ActionMenuItem(styled > 1 ? "Clear Layer Style from \(styled) Layers" : "Clear Layer Style", unless: a.clearStyle(from: targets)) {
                focus()
                session.clearLayerStyle(from: targets)
            },
        ]
    }

    /// A layer row's menu.
    static func layer(_ row: LayerRowModel, session: EditorSession, rename: @escaping @MainActor () -> Void) -> NSMenu {
        let a = session.availability
        let id = row.id
        let layer = session.document.layer(id) ?? row.layer
        let targets = targets(id, session.document)
        let many = targets.count > 1
        var items: [NSMenuItem] = [
            ActionMenuItem("Rename…", rename),
            ActionMenuItem("Duplicate Layer") { session.duplicateLayer(id) },
            ActionMenuItem(many ? "Delete \(targets.count) Layers" : "Delete Layer", unless: a.deleteLayerReason(for: targets)) {
                session.deleteLayers(targets, selecting: many ? nil : id)
            },
            .separator(),
        ]
        if layer.kind == .pixels || layer.raster != nil {
            items.append(ActionMenuItem("Select Pixels", unless: a.loadSelection(for: id)) { session.selectLayerPixels(id) })
        }
        if [.text, .shape, .solidColor, .gradientFill, .patternFill].contains(layer.kind)
            || (layer.raster?.surface.format == .rgba16u && layer.style?.hasVisibleEffects == true) {
            items.append(ActionMenuItem("Rasterize Layer", unless: a.rasterize(for: id)) { session.rasterizeLayer(id) })
        }
        items.append(ActionMenuItem(layer.locks.isEmpty ? "Lock Layer" : "Unlock Layer") {
            session.setLocks(id, layer.locks.isEmpty ? .all : [])
        })
        items.append(ActionMenuItem("Blending Options…", unless: a.layerStyleDialog) { session.openLayerStyle(id) })
        items += styleClipboard(session, id)
        items.append(.separator())
        if let m = layer.mask {
            items.append(ActionMenuItem(m.isEnabled ? "Disable Layer Mask" : "Enable Layer Mask") { session.setMaskEnabled(id, !m.isEnabled) })
            items.append(ActionMenuItem("Invert Layer Mask") { session.invertMask(id) })
            if [.pixels, .gradientFill, .patternFill].contains(layer.kind) {
                items.append(ActionMenuItem("Apply Layer Mask", unless: a.applyMask(for: id)) { session.applyMask(id) })
            }
            items.append(ActionMenuItem("Delete Layer Mask") { session.deleteMask(id) })
        } else {
            items.append(ActionMenuItem("Add Layer Mask", unless: a.canAddMask(for: id)) {
                session.addMask(id, session.document.selection == nil ? .revealAll : .revealSelection)
            })
        }
        if let m = layer.vectorMask {
            let reason = a.editVectorMask(for: id)
            items.append(ActionMenuItem(m.isEnabled ? "Disable Vector Mask" : "Enable Vector Mask", unless: reason) {
                session.toggleVectorMaskEnabled(id)
            })
            items.append(ActionMenuItem(m.isLinked ? "Unlink Vector Mask" : "Link Vector Mask", unless: reason) {
                session.toggleVectorMaskLinked(id)
            })
            items.append(ActionMenuItem("Rasterize Vector Mask", unless: a.rasterizeVectorMask(for: id)) { session.rasterizeVectorMask(id) })
            items.append(ActionMenuItem("Delete Vector Mask", unless: reason) { session.deleteVectorMask(id) })
        } else {
            items.append(ActionMenuItem("Add Vector Mask", unless: a.addVectorMask(for: id)) { session.addVectorMask(id) })
            items.append(ActionMenuItem("Add Vector Mask from Current Path", unless: a.addVectorMaskFromPath(for: id)) {
                session.addVectorMaskFromPath(id)
            })
        }
        items.append(ActionMenuItem(layer.isClippingMask ? "Release Clipping Mask" : "Create Clipping Mask", unless: a.clippingMask(for: id)) {
            session.toggleClippingMask(id)
        })
        items.append(.separator())
        items.append(ActionMenuItem("Bring Forward", unless: a.arrange(up: true, for: id)) { session.moveLayer(id, by: 1) })
        items.append(ActionMenuItem("Send Backward", unless: a.arrange(up: false, for: id)) { session.moveLayer(id, by: -1) })
        if row.state.parentID != nil {
            items.append(ActionMenuItem("Move Out of Group") {
                let doc = session.document
                guard let parent = doc.parentID(of: id) else { return }
                let idx = doc.siblings(of: parent).map { $0.index + 1 } ?? 0
                session.moveLayer(id, toParent: doc.parentID(of: parent), index: idx)
            })
        }
        items.append(.separator())
        items.append(ActionMenuItem("Merge Down", unless: a.mergeDown(for: id)) { session.mergeDown(id) })
        items.append(ActionMenuItem(many ? "Group \(targets.count) Layers" : "Group Layers", unless: a.group(targets)) {
            session.groupLayers(targets)
        })
        if layer.isGroup { items.append(ActionMenuItem("Ungroup Layers", unless: a.ungroup(for: id)) { session.ungroup(id) }) }
        return menu(items)
    }

    /// The "Effects" row's menu (the style's master switch).
    static func effects(_ row: LayerRowModel, session: EditorSession) -> NSMenu? {
        guard let style = row.state.style else { return nil }
        let id = row.id
        let reason = session.availability.layerStyleDialog
        return menu([
            ActionMenuItem("Edit Layer Style…", unless: reason) { session.openLayerStyle(id, page: firstEffectPage(style)) },
            ActionMenuItem(style.isEnabled ? "Hide Effects" : "Show Effects", unless: reason) {
                session.setLayerEffectsEnabled(id, !style.isEnabled)
            },
            .separator(),
        ] + styleClipboard(session, id))
    }

    /// One effect row's menu.
    static func effect(_ k: LayerEffectKind, _ row: LayerRowModel, session: EditorSession) -> NSMenu? {
        guard let style = row.state.style else { return nil }
        let id = row.id
        let on = k.isEnabled(in: style)
        let reason = session.availability.layerStyleDialog
        return menu([
            ActionMenuItem("Edit \(k.displayName)…", unless: reason) { session.openLayerStyle(id, page: .effect(k)) },
            ActionMenuItem(on ? "Hide \(k.displayName)" : "Show \(k.displayName)", unless: reason) { session.setEffectEnabled(id, k, !on) },
            .separator(),
            ActionMenuItem("Delete \(k.displayName)", unless: reason) { session.deleteEffect(id, k) },
        ])
    }
}
