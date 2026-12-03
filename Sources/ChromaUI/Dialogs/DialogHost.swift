// CONTRACT. `DialogHost(request:)` is presented by the shell as a sheet. It reads
// `EditorSession` (optional: File ▸ New may be shown with no document) and `AppModel` from the
// environment, and dismisses itself by clearing `session.activeDialog` and calling `dismiss`.
import ChromaCore
import SwiftUI

public struct DialogHost: View {
    public let request: DialogRequest
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var app: AppModel?
    @Environment(\.dismiss) private var dismiss
    public init(request: DialogRequest) { self.request = request }

    public var body: some View {
        let session = self.session
        let dismiss = self.dismiss
        content
            .environment(app ?? AppModel.shared)
            .environment(\.closeDialog, CloseDialogAction {
                MainActor.assumeIsolated {
                    if session?.activeDialog != nil { session?.activeDialog = nil }
                    dismiss()
                }
            })
    }

    @ViewBuilder private var content: some View {
        switch request {
        case .newDocument: NewDocumentDialog()
        case .about: AboutDialog()
        case .keyboardShortcuts: KeyboardShortcutsDialog()
        default:
            if let session {
                // Document dialogs show stored values by default. Wells for new colors use the picker space.
                documentDialog.environment(session)
                    .environment(\.documentColors, session.layerRows.document.profile.interface.stored)
            } else {
                InfoDialogFrame(title: "No Document") { EmptyNote(text: "Open or create a document first.") }
            }
        }
    }

    @ViewBuilder private var documentDialog: some View {
        switch request {
        case .imageSize: ImageSizeDialog()
        case .canvasSize: CanvasSizeDialog()
        case .rotateCanvas: RotateCanvasDialog()
        case .newGuide: NewGuideDialog()
        case .filter(let k): FilterDialog(kind: k)
        case .adjustment(.posterize) where session?.menuFacts.colorMode == .cmyk && session?.paintTarget != .mask:
            InkPosterizeDialog()
        case .adjustment(let k): AdjustmentDialog(kind: k)
        case .fill: FillDialog()
        case .stroke: StrokeDialog()
        case .modifySelection(let k): ModifySelectionDialog(kind: k)
        case .colorRange: ColorRangeDialog()
        case .selectAndMask: SelectAndMaskDialog()
        case .colorProfile(let convert): ProfileDialog(convert: convert)
        case .colorPicker(let t):
            if let session, let recipe = session.pickerInk, let format = session.snapshot.inkFormat,
               let profile = session.snapshot.cmykProfile {
                SampledInkDialog(target: t, format: format, profile: profile, recipe: recipe)
            } else { ColorPickerDialog(target: t) }
        case .export: ExportDialog()
        case .layerStyle(let id):
            if let session { LayerStyleDialog(session: session, layerID: id) }
        case .globalLight: GlobalLightDialog()
        case .path(let k): PathDialog(kind: k)
        case .newDocument, .about, .keyboardShortcuts: EmptyView()
        }
    }
}
