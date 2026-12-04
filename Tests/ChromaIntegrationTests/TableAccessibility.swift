import AppKit

/// A table as an assistive app reads it. The app gets a row and a cell that AppKit makes, not the table's own views.
@MainActor struct TableAccessibility {
    struct Row: Equatable {
        var name: String
        var isSelected: Bool
    }

    let rows: [Row]
    /// How many rows the table itself says are selected.
    let selectedCount: Int
    var selected: [String] { rows.filter(\.isSelected).map(\.name) }

    init(_ table: NSTableView) {
        func value(_ element: NSObject, _ name: NSAccessibility.Attribute) -> Any? {
            let selector = NSSelectorFromString("accessibilityAttributeValue:")
            return element.responds(to: selector) ? element.perform(selector, with: name.rawValue)?.takeUnretainedValue() : nil
        }
        func children(_ element: NSObject) -> [NSObject] { value(element, .children) as? [NSObject] ?? [] }
        rows = (value(table, .rows) as? [NSObject] ?? []).map { row in
            let cell = children(row).first
            let name = cell.flatMap { value($0, .description) ?? value($0, .title) } as? String
            return Row(name: name ?? "", isSelected: value(row, .selected) as? Bool ?? false)
        }
        selectedCount = (value(table, .selectedRows) as? [Any])?.count ?? 0
    }
}
