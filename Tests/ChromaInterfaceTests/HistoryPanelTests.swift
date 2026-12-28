import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The History panel used from outside: what a person finds in it, presses, types and opens the menu of.
@MainActor
@Suite(.serialized) struct HistoryPanelTests {
    private func session(_ mode: ColorMode = .rgb) throws -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let spec = NewDocumentSpec(name: "Poster", size: IntSize(width: 64, height: 48), colorMode: mode)
        return mode == .cmyk ? try app.createInkDocument(spec, profile: .generic()) : app.createDocument(spec)
    }

    private func host(_ s: EditorSession, height: CGFloat = 320) -> HostedPanel {
        HostedPanel(HistoryPanel().environment(s).environment(s.app), size: CGSize(width: 300, height: height), hasKeyboard: true)
    }

    private func rows(_ panel: HostedPanel) -> [String] {
        let footer: Set<String> = ["New snapshot", "New document from current state", "Delete snapshot"]
        return panel.elements.filter { $0.role == .button && !footer.contains($0.label) }.sorted { $0.frame.maxY > $1.frame.maxY }.map(\.label)
    }

    private func hasSection(_ panel: HostedPanel) -> Bool { panel.elements.contains { $0.role.rawValue == "AXHeading" && [$0.label, $0.value].contains("Snapshots") } }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .cmyk]) func snapshotsAreListedAboveTheSteps(_ mode: ColorMode) throws {
        let s = try session(mode), panel = host(s)
        defer { panel.close() }
        #expect(rows(panel) == ["Open"] && !hasSection(panel), "no section without snapshots")
        s.newLayer()
        #expect(panel.press("New snapshot"))
        #expect(panel.press("New snapshot"))
        #expect(panel.wait { rows(panel) == ["Snapshot 1", "Snapshot 2", "Open", "New Layer"] }, "\(rows(panel))")
        #expect(hasSection(panel))
        s.newLayer()
        #expect(panel.press("Snapshot 1"))
        #expect(s.document.layers.count == 2 && s.history.current.name == "Restore Snapshot 1")
        #expect(panel.wait { rows(panel).last == "Restore Snapshot 1" })
        #expect(panel.press("Snapshot 2"))
        #expect(s.history.current.name == "Restore Snapshot 1", "both are the state the document is in")
        for id in s.snapshots.all.map(\.id) { s.deleteSnapshot(id) }
        #expect(panel.wait { !hasSection(panel) && !rows(panel).contains("Snapshot 1") })
    }

    @Test func everyControlExplainsItselfAndDeleteSaysWhyNot() throws {
        let s = try session(), panel = host(s)
        defer { panel.close() }
        for label in ["New snapshot", "New document from current state", "Delete snapshot"] {
            let button = try #require(panel.button(label))
            #expect(!button.help.isEmpty)
            #expect(button.isEnabled == (label != "Delete snapshot"), "\(label)")
        }
        #expect(panel.button("Delete snapshot")?.help == "There are no snapshots.")
        let first = s.takeSnapshot()
        #expect(panel.wait { panel.button("Delete snapshot")?.help == "Select a snapshot to delete it." })
        #expect(panel.button("Delete snapshot")?.isEnabled == false)
        #expect(panel.button("Snapshot 1")?.help == "Click to restore this snapshot. Double-click to rename it.")

        #expect(panel.press("New snapshot"))
        #expect(panel.wait { panel.button("Delete snapshot")?.help == "Delete “Snapshot 2”" }, "a new snapshot is the selected one")
        #expect(panel.press("Delete snapshot"))
        #expect(s.snapshots.all.map(\.id) == [first])
        #expect(panel.wait { panel.button("Delete snapshot")?.isEnabled == false }, "deleting selects no other, so a second press deletes nothing")
        #expect(panel.press("Snapshot 1"))
        #expect(panel.wait { panel.button("Delete snapshot")?.isEnabled == true })
        #expect(panel.press("Delete snapshot") && s.snapshots.isEmpty)
    }

    @Test func newDocumentFromCurrentStateOpensACopy() throws {
        let s = try session(), panel = host(s)
        defer { panel.close() }
        s.newLayer()
        #expect(panel.press("New document from current state"))
        let copy = try #require(s.app.sessions.last)
        #expect(copy !== s && copy.displayName == "Poster copy" && copy.document.layers.count == 2 && copy.history.entries.count == 1)
    }

    @Test func theContextMenusActOnTheRowTheyAreOpenedOn() throws {
        let s = try session(), panel = host(s)
        defer { panel.close() }
        s.newLayer()
        s.takeSnapshot()
        s.newLayer()
        s.takeSnapshot()
        #expect(panel.wait { rows(panel).count == 5 })

        let step = try #require(panel.menu(of: "New Layer"))
        #expect(step.items.map(\.title) == ["New Document from Step"] && step.items.allSatisfy(\.isEnabled))
        let opened = try #require(panel.menu(of: "Open"))
        panel.choose("New Document from Step", in: opened)
        #expect(s.app.sessions.last?.document.layers.count == 1 && s.history.currentIndex == 2, "the step, without going to it")

        let snapshot = try #require(panel.menu(of: "Snapshot 1"))
        #expect(snapshot.items.map(\.title) == ["Rename", "New Document from Snapshot", "", "Delete"])
        panel.choose("New Document from Snapshot", in: snapshot)
        #expect(s.app.sessions.count == 3 && s.app.sessions.last?.document.layers.count == 2)
        panel.choose("Delete", in: snapshot)
        #expect(s.snapshots.all.map(\.name) == ["Snapshot 2"] && s.history.current.name == "New Layer")
        #expect(panel.wait { !rows(panel).contains("Snapshot 1") })
        panel.choose("Rename", in: try #require(panel.menu(of: "Snapshot 2")))
        #expect(panel.wait { panel.field("Snapshot name") != nil })
    }

    @Test func renamingKeepsTheNameOnReturnOrLeavingAndDropsItOnEscape() throws {
        let s = try session(), panel = host(s)
        defer { panel.close() }
        s.takeSnapshot()
        s.newLayer()
        func rename(_ label: String, typing text: String, then end: (NSTextView) -> Void) throws {
            #expect(panel.wait { panel.button(label) != nil })
            #expect(panel.perform("Rename", on: label))
            try #require(panel.wait { panel.window.firstResponder is NSTextView })
            let editor = try #require(panel.window.firstResponder as? NSTextView)
            #expect(editor.selectedRange().length == label.count, "the name is ready to type over")
            editor.insertText(text, replacementRange: editor.selectedRange())
            panel.settle()
            end(editor)
            #expect(panel.wait { panel.field("Snapshot name") == nil })
        }
        try rename("Snapshot 1", typing: "Sketch") { $0.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        #expect(s.snapshots.all.map(\.name) == ["Sketch"])
        try rename("Sketch", typing: "Wrong") { $0.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
        #expect(s.snapshots.all.map(\.name) == ["Sketch"])
        try rename("Sketch", typing: "Final") { _ in panel.window.makeFirstResponder(nil) }
        #expect(s.snapshots.all.map(\.name) == ["Final"])
        try rename("Final", typing: "  ") { $0.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        #expect(s.snapshots.all.map(\.name) == ["Final"], "a snapshot always has a name")
        #expect(s.history.current.name == "New Layer", "renaming restores nothing")
    }

    /// Clicks, as the window gets them: one restores, two rename without restoring.
    @Test func aClickRestoresAndADoubleClickRenames() throws {
        let s = try session(), (panel, _) = try hostBesideCanvas(s)
        defer { panel.close() }
        s.takeSnapshot()
        s.newLayer()
        #expect(panel.wait { rows(panel).count == 3 })
        panel.click("Snapshot 1", count: 2)
        #expect(panel.wait { panel.field("Snapshot name") != nil })
        #expect(s.history.current.name == "New Layer")
        try #require(panel.wait { panel.window.firstResponder is NSTextView })
        (panel.window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(panel.wait { panel.button("Snapshot 1") != nil })
        panel.key(.delete)
        #expect(s.snapshots.all.count == 1, "the keyboard doesn't go to the list after the name")
        panel.click("Snapshot 1", count: 1)
        #expect(panel.wait { s.history.current.name == "Restore Snapshot 1" })
        // The keyboard stays with the canvas, so Delete there never deletes the snapshot.
        panel.key(.delete)
        #expect(s.snapshots.all.count == 1)
    }

    /// Tab reaches the snapshots as it reaches the steps. Moving through them restores nothing.
    @Test func theKeyboardSelectsRestoresRenamesAndDeletes() throws {
        let s = try session(), panel = host(s)
        defer { panel.close() }
        s.takeSnapshot()
        s.newLayer()
        s.takeSnapshot()
        s.newLayer()
        #expect(panel.wait { rows(panel).count == 5 })
        #expect(panel.focusList(of: "Snapshot 1"))
        panel.key(.upArrow)
        panel.key(.upArrow)
        #expect(panel.wait { panel.button("Delete snapshot")?.help == "Delete “Snapshot 1”" })
        panel.key(.downArrow)
        #expect(panel.wait { panel.button("Delete snapshot")?.help == "Delete “Snapshot 2”" })
        #expect(s.history.current.name == "New Layer")
        panel.key(.upArrow)
        panel.key(.space)
        #expect(panel.wait { s.history.current.name == "Restore Snapshot 1" } && s.document.layers.count == 1)
        panel.key(.delete)
        #expect(panel.wait { s.snapshots.all.map(\.name) == ["Snapshot 2"] })
        panel.key(.downArrow)
        panel.key(.return)
        #expect(panel.wait { panel.field("Snapshot name") != nil && panel.window.firstResponder is NSTextView })
        let editor = try #require(panel.window.firstResponder as? NSTextView)
        editor.insertText("Final", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(panel.wait { panel.button("Final") != nil })
        // The keyboard is back in the list.
        panel.key(.delete)
        #expect(panel.wait { s.snapshots.isEmpty })
    }

    // MARK: Beside the canvas

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private func hostBesideCanvas(_ s: EditorSession) throws -> (HostedPanel, CanvasNSView) {
        let view = HStack(spacing: 0) {
            CanvasView(session: s)
            HistoryPanel().frame(width: 300)
        }
        let panel = HostedPanel(view.environment(s).environment(s.app), size: CGSize(width: 800, height: 400), hasKeyboard: true)
        _ = panel.wait { find(CanvasNSView.self, in: panel.host)?.window != nil }
        return (panel, try #require(find(CanvasNSView.self, in: panel.host)))
    }

    /// A painted layer, so the Move tool's arrows have something to move, and a step before it to go back to.
    private func paintedSession() throws -> (EditorSession, () -> Int?) {
        let s = try session()
        s.newLayer()
        var buffer = PixelBuffer(width: 8, height: 8)
        buffer.fill(RGBA(r: 1, g: 0, b: 0))
        let id = try #require(s.document.activeLayerID)
        s.perform("Paint") { $0.updateLayer(id) { $0.content = .pixels(RasterContent(buffer: buffer, format: .rgba8)) } }
        s.perform("Later") { $0.layers[0].opacity = 0.5 }
        s.selectTool(.move)
        return (s, { s.document.activeLayer?.raster?.contentBounds()?.minY })
    }

    /// A click on a step leaves the keyboard with the canvas, where the arrows move the layer.
    @Test func aClickOnAStepLeavesTheKeyboardWithTheCanvas() throws {
        let (s, top) = try paintedSession()
        let (panel, canvas) = try hostBesideCanvas(s)
        defer { panel.close() }
        #expect(panel.wait { panel.window.firstResponder === canvas })
        #expect(panel.wait { panel.button("Paint") != nil })
        panel.click("Paint", count: 1)
        #expect(panel.wait { s.history.current.name == "Paint" })
        #expect(panel.wait { panel.window.firstResponder === canvas }, "\(String(describing: panel.window.firstResponder))")
        let before = try #require(top())
        panel.key(.downArrow, throughApp: true)
        #expect(panel.wait { top() == before + 1 }, "the arrow moved the layer: \(String(describing: top()))")
        #expect(s.history.entries.map(\.name).prefix(3) == ["Open", "New Layer", "Paint"])
    }

    /// Tab still gives the list its keys, and a press in the list below its steps takes nothing either.
    @Test func tabReachesTheStepsAndAnyClickInThemGivesTheKeyboardBack() throws {
        let (s, _) = try paintedSession()
        let (panel, canvas) = try hostBesideCanvas(s)
        defer { panel.close() }
        #expect(panel.wait { panel.window.firstResponder === canvas && panel.button("Paint") != nil })
        panel.window.makeFirstResponder(nil)
        #expect(panel.focusList(of: "Paint"))
        panel.key(.upArrow)
        #expect(panel.wait { s.history.current.name == "Paint" })
        panel.key(.upArrow)
        #expect(panel.wait { s.history.current.name == "New Layer" })
        panel.key(.downArrow)
        #expect(panel.wait { s.history.current.name == "Paint" }, "the list keeps the keyboard while its own keys are used")
        #expect(panel.window.firstResponder !== canvas)
        panel.click("Later", count: 1)
        #expect(panel.wait { s.history.current.name == "Later" && panel.window.firstResponder === canvas })

        let last = try #require(panel.button("Later")).frame
        panel.click(at: CGPoint(x: last.midX, y: last.minY - 60))
        #expect(panel.wait { panel.window.firstResponder === canvas }, "\(String(describing: panel.window.firstResponder))")
        #expect(s.history.current.name == "Later")
    }

    /// The same for a snapshot. Its name field keeps the keyboard while it is open, and gives it back to the canvas.
    @Test func snapshotClicksAndRenamingGiveTheKeyboardBack() throws {
        let (s, top) = try paintedSession()
        s.takeSnapshot()
        // Restoring the state the document is in would do nothing, so there would be nothing to wait for.
        s.perform("After") { $0.layers[0].opacity = 0.75 }
        let (panel, canvas) = try hostBesideCanvas(s)
        defer { panel.close() }
        #expect(panel.wait { panel.window.firstResponder === canvas && panel.button("Snapshot 1") != nil })
        panel.click("Snapshot 1", count: 1)
        // A single click restores once no second one can follow, which takes as long as the system waits for one.
        #expect(panel.wait { s.history.current.name == "Restore Snapshot 1" })
        #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
        let before = try #require(top())
        panel.key(.downArrow, throughApp: true)
        #expect(panel.wait { top() == before + 1 })

        panel.click("Snapshot 1", count: 2)
        #expect(panel.wait { panel.focused?.label == "Snapshot name" })
        for _ in 0..<20 { panel.settle() }
        #expect(panel.focused?.label == "Snapshot name", "the field keeps the keyboard")
        let editor = try #require(panel.window.firstResponder as? NSTextView)
        editor.insertText("Sketch", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(panel.wait { panel.button("Sketch") != nil })
        panel.key(.downArrow, throughApp: true)
        #expect(panel.wait { top() == before + 2 })
    }

    // MARK: Before a click restores

    /// Runs `attempt` on two snapshots of different states, the first one selected and restored, beside the canvas. One
    /// that returns false found that the machine stalled and its clicks weren't what they should be, so it starts again.
    private func withFirstRestored(_ attempt: (EditorSession, HostedPanel, CanvasNSView) throws -> Bool) throws {
        for _ in 0..<10 {
            let s = try session()
            s.takeSnapshot()
            s.newLayer()
            s.takeSnapshot()
            s.newLayer()
            let (panel, canvas) = try hostBesideCanvas(s)
            defer { panel.close() }
            try #require(panel.wait { panel.button("Snapshot 2") != nil })
            #expect(panel.press("Snapshot 1") && s.history.current.name == "Restore Snapshot 1")
            try #require(panel.wait { trash(panel) == "Delete “Snapshot 1”" && panel.window.firstResponder === canvas })
            if try attempt(s, panel, canvas) { return }
        }
        Issue.record("the machine stalled in every attempt")
    }
    private func trash(_ panel: HostedPanel) -> String? { panel.button("Delete snapshot")?.help }

    /// Clicks without turning the run loop. False when the presses took so long that SwiftUI can have made something else
    /// of them: single clicks of a double-click, or nothing of a click held too long.
    private func click(_ label: String, count: Int, in panel: HostedPanel) throws -> Bool {
        try #require(panel.click(label, count: count, settling: false), "no row “\(label)”") < min(0.2, NSEvent.doubleClickInterval / 2)
    }
    /// Presses a row and lets go below the list, without turning the run loop.
    private func dragOff(_ label: String, in panel: HostedPanel) throws {
        let row = try #require(panel.button(label)).frame
        let p = panel.window.convertPoint(fromScreen: NSPoint(x: row.midX, y: row.midY))
        let start = CGPoint(x: p.x, y: panel.host.bounds.height - p.y)
        panel.drag(from: start, to: CGPoint(x: start.x, y: start.y + 120), settling: false)
    }
    /// For what must not happen: runs the interface until a click before this can't be waiting for a second one, and then
    /// some more turns, so a restore that was due has run even if the machine stalled across the deadline.
    private func passTheDoubleClick(in panel: HostedPanel) {
        let end = Date().addingTimeInterval(max(0.6, NSEvent.doubleClickInterval + 0.1))
        var turnsAfter = 0
        while turnsAfter < 10 {
            if Date() >= end { turnsAfter += 1 }
            panel.settle()
        }
    }

    /// A click restores only once no second one can follow. The keyboard is back with the canvas before that.
    @Test func deleteRightAfterAClickDeletesNoSnapshot() throws {
        try withFirstRestored { s, panel, canvas in
            guard try click("Snapshot 2", count: 1, in: panel) else { return false }
            #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
            #expect(s.history.current.name == "Restore Snapshot 1", "the click has yet to restore")
            panel.key(.delete)
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"])
            var leftCanvas = false
            #expect(panel.wait {
                leftCanvas = leftCanvas || panel.window.firstResponder !== canvas
                return s.history.current.name == "Restore Snapshot 2"
            })
            #expect(!leftCanvas, "the list doesn't take the keyboard again")
            panel.key(.delete)
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"])
            return true
        }
    }

    @Test func theTrashButtonRightAfterAClickDeletesTheClickedSnapshot() throws {
        try withFirstRestored { s, panel, _ in
            guard try click("Snapshot 2", count: 1, in: panel) else { return false }
            panel.host.layoutSubtreeIfNeeded()
            #expect(trash(panel) == "Delete “Snapshot 2”")
            #expect(s.history.current.name == "Restore Snapshot 1", "the click has yet to restore")
            #expect(panel.press("Delete snapshot"))
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1"])
            passTheDoubleClick(in: panel)
            #expect(s.history.current.name == "Restore Snapshot 1", "a deleted snapshot isn't restored")
            #expect(trash(panel) == "Select a snapshot to delete it.")
            return true
        }
    }

    /// A press that ends elsewhere restores nothing, but it gave the list the keyboard too.
    @Test func deleteAfterAPressThatLeavesTheRowDeletesNoSnapshot() throws {
        try withFirstRestored { s, panel, canvas in
            try dragOff("Snapshot 2", in: panel)
            #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
            panel.key(.delete)
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"])
            passTheDoubleClick(in: panel)
            #expect(s.history.current.name == "Restore Snapshot 1")
            #expect(trash(panel) == "Delete “Snapshot 2”", "the press was on that row")
            return true
        }
    }

    /// A click's restore comes after a press on another row, and leaves that row selected.
    @Test func aRestoreLeavesTheSelectionAlone() throws {
        try withFirstRestored { s, panel, _ in
            s.newLayer()
            guard try click("Snapshot 1", count: 1, in: panel) else { return false }
            #expect(s.history.current.name == "New Layer", "the click has yet to restore")
            try dragOff("Snapshot 2", in: panel)
            // SwiftUI also runs a restore that is overdue when it gets the next event.
            guard s.history.current.name != "Restore Snapshot 1" else { return false }
            #expect(s.history.current.name == "New Layer")
            #expect(panel.wait { s.history.current.name == "Restore Snapshot 1" && rows(panel).last == "Restore Snapshot 1" })
            #expect(trash(panel) == "Delete “Snapshot 2”")
            return true
        }
    }

    /// A press takes the time it takes. It restores where it ends on its row, and nowhere else.
    @Test(arguments: [true, false]) func aLongPressRestoresWhereItEndsOnTheRow(_ ends: Bool) throws {
        try withFirstRestored { s, panel, canvas in
            let row = try #require(panel.button("Snapshot 2")).frame, point = NSPoint(x: row.midX, y: row.midY)
            panel.press(at: point)
            // Longer than SwiftUI lets a tap take.
            let end = Date().addingTimeInterval(1.5)
            while Date() < end { panel.settle() }
            #expect(s.history.current.name == "Restore Snapshot 1", "it has yet to end")
            let place = ends ? point : NSPoint(x: point.x, y: row.minY - 100)
            panel.move(to: place)
            panel.release(at: place)
            if ends { #expect(panel.wait { s.history.current.name == "Restore Snapshot 2" }) }
            passTheDoubleClick(in: panel)
            #expect(s.history.current.name == (ends ? "Restore Snapshot 2" : "Restore Snapshot 1"))
            #expect(s.history.entries.count { $0.name == "Restore Snapshot 2" } == (ends ? 1 : 0))
            #expect(trash(panel) == "Delete “Snapshot 2”" && panel.window.firstResponder === canvas)
            return true
        }
    }

    // MARK: Presses beside a row, or that haven't ended

    /// Delete during a press goes to the canvas, as it does after one.
    @Test func deleteDuringAPressDeletesNoSnapshot() throws {
        try withFirstRestored { s, panel, canvas in
            let row = try #require(panel.button("Snapshot 2")).frame, point = NSPoint(x: row.midX, y: row.midY)
            panel.press(at: point)
            #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
            panel.key(.delete)
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"])
            panel.release(at: point)
            return true
        }
    }

    /// The list's edges and the space below its rows.
    @Test func deleteAfterAClickBesideTheRowsDeletesNoSnapshot() throws {
        try withFirstRestored { s, panel, canvas in
            let first = try #require(panel.button("Snapshot 1")).frame, last = try #require(panel.button("Snapshot 2")).frame
            for y in [first.maxY + Theme.space1 / 2, last.minY - Theme.space1 / 2] {
                panel.click(at: NSPoint(x: last.midX, y: y))
                #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
                panel.key(.delete)
                #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"])
            }
            passTheDoubleClick(in: panel)
            #expect(s.history.current.name == "Restore Snapshot 1" && trash(panel) == "Delete “Snapshot 1”")
            return true
        }
    }

    /// The icon of the row being renamed ends the name and is no way to the list's keys.
    @Test func deleteAfterAClickOnTheIconOfANameBeingTypedDeletesNoSnapshot() throws {
        try withFirstRestored { s, panel, canvas in
            #expect(panel.perform("Rename", on: "Snapshot 1"))
            try #require(panel.wait { panel.focused?.label == "Snapshot name" })
            let editor = try #require(panel.window.firstResponder as? NSTextView)
            editor.insertText("Sketch", replacementRange: editor.selectedRange())
            let field = try #require(panel.field("Snapshot name")).frame
            panel.click(at: NSPoint(x: field.minX - 16, y: field.midY))
            #expect(panel.wait { s.snapshots.all.map(\.name) == ["Sketch", "Snapshot 2"] })
            #expect(panel.wait { panel.window.firstResponder === canvas }, "\(String(describing: panel.window.firstResponder))")
            panel.key(.delete)
            #expect(s.snapshots.all.map(\.name) == ["Sketch", "Snapshot 2"])
            return true
        }
    }

    @Test func aDoubleClickNeverRestores() throws {
        try withFirstRestored { s, panel, _ in
            guard try click("Snapshot 2", count: 2, in: panel) else { return false }
            #expect(panel.wait { panel.focused?.label == "Snapshot name" })
            passTheDoubleClick(in: panel)
            #expect(panel.focused?.label == "Snapshot name", "the field keeps the keyboard")
            #expect(s.history.current.name == "Restore Snapshot 1")
            return true
        }
    }

    /// A click on another snapshot before the name field appears calls the field off.
    @Test func aClickElsewhereRightAfterADoubleClickKeepsTheKeyboardWithTheCanvas() throws {
        try withFirstRestored { s, panel, canvas in
            s.newLayer()
            guard try click("Snapshot 2", count: 2, in: panel), try click("Snapshot 1", count: 1, in: panel) else { return false }
            var fieldAppeared = false, leftCanvas = false
            #expect(panel.wait {
                fieldAppeared = fieldAppeared || panel.field("Snapshot name") != nil
                leftCanvas = leftCanvas || panel.window.firstResponder !== canvas
                return s.history.current.name == "Restore Snapshot 1"
            })
            #expect(!fieldAppeared && !leftCanvas)
            #expect(!s.history.entries.contains { $0.name == "Restore Snapshot 2" }, "the double-click was one")
            return true
        }
    }

    @Test func aClickElsewhereKeepsTheNameBeingTyped() throws {
        try withFirstRestored { s, panel, canvas in
            #expect(panel.perform("Rename", on: "Snapshot 1"))
            try #require(panel.wait { panel.focused?.label == "Snapshot name" })
            let editor = try #require(panel.window.firstResponder as? NSTextView)
            editor.insertText("Sketch", replacementRange: editor.selectedRange())
            panel.settle()
            #expect(s.snapshots.all.map(\.name) == ["Snapshot 1", "Snapshot 2"], "the name is still being typed")
            guard try click("Snapshot 2", count: 1, in: panel) else { return false }
            #expect(s.snapshots.all.map(\.name) == ["Sketch", "Snapshot 2"])
            #expect(panel.window.firstResponder === canvas, "\(String(describing: panel.window.firstResponder))")
            panel.host.layoutSubtreeIfNeeded()
            #expect(trash(panel) == "Delete “Snapshot 2”")
            #expect(panel.wait { s.history.current.name == "Restore Snapshot 2" })
            #expect(panel.button("Sketch") != nil && panel.field("Snapshot name") == nil)
            #expect(trash(panel) == "Delete “Snapshot 2”" && panel.window.firstResponder === canvas)
            return true
        }
    }
}
