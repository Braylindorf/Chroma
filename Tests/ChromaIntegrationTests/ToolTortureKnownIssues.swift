import Darwin

/// Cases the torture matrix knows fail today, with the reason. A case is `tool|scenario`: tool is a
/// `TortureTool.name`, scenario is `kind:<kind>[+sel][@16]` (layerKinds) or `<phase>:<op>` (interleavings).
/// Patterns are fnmatch globs; the first entry whose tool and scenario patterns both match gives the reason.
/// When a fix makes a listed case pass, the suite fails with "known issue was not recorded": delete the
/// entry (or narrow it) in the same change.
enum TortureKnownIssues {
    struct Reason { let text: String; let intermittent: Bool }

    private struct Entry {
        let tools: [String]
        let scenarios: [String]
        let reason: String
        var intermittent = false
    }

    static let paint = ["blur", "brush", "burn", "cloneStamp", "dodge", "eraser", "gradient", "pencil", "sharpen",
                        "smudge", "sponge", "spotHealing"]
    static let shapes = ["ellipse", "line", "polygon", "rectangle"]
    /// Commands that commit through `EditorSession.perform` (or `commit`) while a gesture's edit is live.
    private static let committing = ["addLayer", "canvasSize", "propertiesCanvas", "deleteOther", "deselect", "hide", "imageCrop", "opacity",
                                     "rotate", "selectAll"]
    private static func mid(_ ops: [String]) -> [String] { ops.map { "mid:\($0)" } }
    /// Commands whose effect Move/Free Transform revert (everything except Escape/Return/undo/tool switches).
    private static let reverting = committing + ["adjustment", "copyPaste", "deleteActive", "filter", "historyJump", "lock",
                                                 "redo", "switchLayer"]

    /// Empty: every case the matrix covers passes. Add an entry (with its reason) only for a newly
    /// found failure that can't be fixed in the same change.
    private static let entries: [Entry] = []

    /// Tools that `ToolTortureTiming` allows over 1 ms per drag event on the timing documents. Remove a
    /// tool once its drag p95 is under the budget.
    static let timing = Set(["freeTransform", "gradient"] + shapes)

    static func reason(tool: String, scenario: String) -> Reason? {
        for e in entries where e.tools.contains(where: { fnmatch($0, tool, 0) == 0 })
            && e.scenarios.contains(where: { fnmatch($0, scenario, 0) == 0 }) {
            return Reason(text: e.reason, intermittent: e.intermittent)
        }
        return nil
    }
}
