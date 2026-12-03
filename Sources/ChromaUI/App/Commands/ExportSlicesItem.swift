import SwiftUI

/// File ▸ Export ▸ Export Slices…. Its reason depends on the document's slices, so it observes every structure
/// change (`snapshot`). In a view of its own, that updates this item instead of rebuilding the File menu.
struct ExportSlicesItem: View {
    let session: EditorSession?

    var body: some View {
        Button("Export Slices…") { if let session { SliceExport.run(session) } }
            .disabledMenuItem(because: session == nil ? "Open a document to export."
                : session.flatMap { SliceExport.unavailableReason(in: $0.snapshot) })
    }
}
