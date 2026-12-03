// CONTRACT. The shell presents these dialogs; `DialogHost` builds them.
import ChromaCore

public enum ColorTarget: String, Hashable, Sendable { case foreground, background }

public enum SelectionModifyKind: String, Hashable, Sendable { case expand, contract, border, smooth, feather }

/// A modal dialog the shell should present as a sheet on the document window.
public enum DialogRequest: Identifiable, Hashable, Sendable {
    case newDocument
    case imageSize
    case canvasSize
    case rotateCanvas
    /// Filter ▸ <kind>… with live preview on the canvas.
    case filter(FilterKind)
    /// Image ▸ Adjustments ▸ <kind>… applied destructively to the active layer, with live preview.
    case adjustment(AdjustmentKind)
    case fill
    case stroke
    case modifySelection(SelectionModifyKind)
    case colorRange
    /// Select ▸ Select and Mask… (also the selection tools' options-bar button).
    case selectAndMask
    case colorPicker(ColorTarget)
    case inkProfile(convert: Bool)
    /// Edit ▸ Assign Profile… / Convert to Profile… in RGB, Grayscale and CMYK (`inkProfile` opens the same dialog).
    case colorProfile(convert: Bool)
    case export
    case layerStyle(LayerID)
    /// The Paths panel's Make Selection…, Make Work Path…, Fill Path… and Stroke Path….
    case path(PathDialogKind)
    /// Layer ▸ Layer Style ▸ Global Light…
    case globalLight
    case keyboardShortcuts
    case about

    public var id: String {
        switch self {
        case .filter(let k): "filter.\(k.rawValue)"
        case .adjustment(let k): "adjustment.\(k.rawValue)"
        case .modifySelection(let k): "modify.\(k.rawValue)"
        case .colorPicker(let t): "color.\(t.rawValue)"
        case .layerStyle(let id): "style.\(id)"
        case .path(let k): "path.\(k.rawValue)"
        default: String(describing: self)
        }
    }
}

extension DialogRequest {
    /// The capability the session checks before presenting the dialog. Filters have none here: support depends
    /// on the kind, so `EditorSession.filterReason` decides for the menu and the dialog alike.
    var inkOperation: InkOperation? {
        switch self {
        case .imageSize: .imageSize
        case .rotateCanvas: .rotate
        case .canvasSize: .canvasSize
        case .adjustment(let k): .adjustment(k)
        case .stroke: .stroke
        case .colorRange: .colorSelection
        case .layerStyle, .globalLight: .layerEffects
        default: nil
        }
    }
}
