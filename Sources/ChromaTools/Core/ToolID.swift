// CONTRACT.

/// Every tool. `group` names the tool palette slot it lives in; `Group.tools` is the slot's flyout order.
/// Raw values are permanent; `Group` raw values are not persisted.
public enum ToolID: String, Codable, Sendable, CaseIterable, Identifiable {
    case move, artboard
    case rectangularMarquee, ellipticalMarquee, singleRowMarquee, singleColumnMarquee
    case selectionBrush, lasso, polygonalLasso, magneticLasso
    case objectSelection, quickSelection, magicWand
    case crop, perspectiveCrop, slice, sliceSelect
    case eyedropper, colorSampler, ruler
    case spotHealing, remove, healingBrush, patch, contentAwareMove, redEye
    case brush, pencil, colorReplacement, mixerBrush
    case cloneStamp, patternStamp
    case eraser, backgroundEraser, magicEraser
    case gradient, paintBucket
    case blur, sharpen, smudge
    /// In Float32 RGB, raises signed exposure with tone-range weights held at the black and white endpoints.
    case dodge
    /// In Float32 RGB, lowers signed exposure with tone-range weights held at the black and white endpoints.
    case burn
    /// In Float32 RGB, scales chroma about the original luminance, including outside nominal black and white.
    case sponge
    case pen, freeformPen, curvaturePen, addAnchorPoint, deleteAnchorPoint, convertPoint
    case pathSelection, directSelection
    case text
    case rectangle, ellipse, polygon, line
    case hand, zoom
    case rotateView

    public var id: String { rawValue }

    /// One tool palette slot. The palette's clusters (`ToolPalette`) set the slot order.
    public enum Group: Int, CaseIterable, Sendable {
        case move, marquee, lasso, wand, crop, eyedropper, healing, brush, eraser, fill, retouch, toning, text, shape, hand, zoom
        case stamp, pen, pathSelection

        /// The slot's tools in flyout order. The first is the slot's default.
        public var tools: [ToolID] {
            switch self {
            case .move: [.move, .artboard]
            case .marquee: [.rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee]
            case .lasso: [.selectionBrush, .lasso, .polygonalLasso, .magneticLasso]
            case .wand: [.objectSelection, .quickSelection, .magicWand]
            case .crop: [.crop, .perspectiveCrop, .slice, .sliceSelect]
            case .eyedropper: [.eyedropper, .colorSampler, .ruler]
            case .healing: [.spotHealing, .remove, .healingBrush, .patch, .contentAwareMove, .redEye]
            case .brush: [.brush, .pencil, .colorReplacement, .mixerBrush]
            case .stamp: [.cloneStamp, .patternStamp]
            case .eraser: [.eraser, .backgroundEraser, .magicEraser]
            case .fill: [.gradient, .paintBucket]
            case .retouch: [.blur, .sharpen, .smudge]
            case .toning: [.dodge, .burn, .sponge]
            case .pen: [.pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint]
            case .pathSelection: [.pathSelection, .directSelection]
            case .text: [.text]
            case .shape: [.rectangle, .ellipse, .polygon, .line]
            case .hand: [.hand, .rotateView]
            case .zoom: [.zoom]
            }
        }

        /// Single-key shortcut (Shift+key cycles the slot's available tools).
        public var shortcut: Character {
            switch self {
            case .move: "v"
            case .marquee: "m"
            case .lasso: "l"
            case .wand: "w"
            case .crop: "c"
            case .eyedropper: "i"
            case .healing: "j"
            case .brush: "b"
            case .stamp: "s"
            case .eraser: "e"
            case .fill: "g"
            case .retouch: "r"
            case .toning: "o"
            case .pen: "p"
            case .pathSelection: "a"
            case .text: "t"
            case .shape: "u"
            case .hand: "h"
            case .zoom: "z"
            }
        }
    }

    /// The slot holding this tool. Every tool is in exactly one group's list (`ToolCatalogTests` checks it).
    public var group: Group { Self.groupOf[self] ?? .move }

    private static let groupOf: [ToolID: Group] = Dictionary(
        Group.allCases.flatMap { g in g.tools.map { ($0, g) } }, uniquingKeysWith: { first, _ in first })

    /// Tools in the palette whose engine isn't written yet. Each is shown in its flyout, disabled with
    /// "isn't built yet", refused by `EditorSession.setActiveTool` and made as a `PlaceholderTool`. A tool
    /// leaves this set in the change that builds it.
    public static let unbuilt: Set<ToolID> = [
    ]

    public var isBuilt: Bool { !Self.unbuilt.contains(self) }

    /// Every tool that can be chosen in some document, in declaration order.
    public static var built: [ToolID] { allCases.filter(\.isBuilt) }

    public var displayName: String {
        switch self {
        case .move: "Move"
        case .rectangularMarquee: "Rectangular Marquee"
        case .ellipticalMarquee: "Elliptical Marquee"
        case .lasso: "Lasso"
        case .polygonalLasso: "Polygonal Lasso"
        case .magicWand: "Magic Wand"
        case .quickSelection: "Quick Selection"
        case .crop: "Crop"
        case .eyedropper: "Eyedropper"
        case .spotHealing: "Spot Healing Brush"
        case .cloneStamp: "Clone Stamp"
        case .brush: "Brush"
        case .pencil: "Pencil"
        case .eraser: "Eraser"
        case .gradient: "Gradient"
        case .paintBucket: "Paint Bucket"
        case .blur: "Blur"
        case .sharpen: "Sharpen"
        case .smudge: "Smudge"
        case .dodge: "Dodge"
        case .burn: "Burn"
        case .sponge: "Sponge"
        case .text: "Type"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .polygon: "Polygon"
        case .line: "Line"
        case .artboard: "Artboard"
        case .singleRowMarquee: "Single Row Marquee"
        case .singleColumnMarquee: "Single Column Marquee"
        case .selectionBrush: "Selection Brush"
        case .magneticLasso: "Magnetic Lasso"
        case .objectSelection: "Object Selection"
        case .perspectiveCrop: "Perspective Crop"
        case .slice: "Slice"
        case .sliceSelect: "Slice Select"
        case .colorSampler: "Color Sampler"
        case .ruler: "Ruler"
        case .remove: "Remove"
        case .healingBrush: "Healing Brush"
        case .patch: "Patch"
        case .contentAwareMove: "Content-Aware Move"
        case .redEye: "Red Eye"
        case .colorReplacement: "Color Replacement"
        case .mixerBrush: "Mixer Brush"
        case .patternStamp: "Pattern Stamp"
        case .backgroundEraser: "Background Eraser"
        case .magicEraser: "Magic Eraser"
        case .pen: "Pen"
        case .freeformPen: "Freeform Pen"
        case .curvaturePen: "Curvature Pen"
        case .addAnchorPoint: "Add Anchor Point"
        case .deleteAnchorPoint: "Delete Anchor Point"
        case .convertPoint: "Convert Point"
        case .pathSelection: "Path Selection"
        case .directSelection: "Direct Selection"
        case .hand: "Hand"
        case .rotateView: "Rotate View"
        case .zoom: "Zoom"
        }
    }

    /// Single-key shortcut: the slot's (Shift+key cycles the slot's available tools).
    public var shortcut: Character { group.shortcut }

    /// SF Symbol name for the palette.
    public var symbol: String {
        switch self {
        case .move: "arrow.up.and.down.and.arrow.left.and.right"
        case .rectangularMarquee: "rectangle.dashed"
        case .ellipticalMarquee: "circle.dashed"
        case .lasso: "lasso"
        case .polygonalLasso: "skew"
        case .magicWand: "wand.and.stars"
        case .quickSelection: "wand.and.rays"
        case .crop: "crop"
        case .eyedropper: "eyedropper"
        case .spotHealing: "bandage"
        case .cloneStamp: "seal"
        case .brush: "paintbrush.pointed"
        case .pencil: "pencil"
        case .eraser: "eraser"
        case .gradient: "square.bottomhalf.filled"
        case .paintBucket: "drop"
        case .blur: "drop.halffull"
        case .sharpen: "triangle"
        case .smudge: "hand.point.up"
        case .dodge: "circle.lefthalf.filled"
        case .burn: "flame"
        case .sponge: "aqi.medium"
        case .text: "textformat"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .polygon: "hexagon"
        case .line: "line.diagonal"
        case .artboard: "rectangle.on.rectangle.angled"
        case .singleRowMarquee: "arrow.left.and.right.square"
        case .singleColumnMarquee: "arrow.up.and.down.square"
        case .selectionBrush: "scribble.variable"
        case .magneticLasso: "lasso.badge.sparkles"
        case .objectSelection: "square.dashed.inset.filled"
        case .perspectiveCrop: "perspective"
        case .slice: "square.split.diagonal"
        case .sliceSelect: "cursorarrow.and.square.on.square.dashed"
        case .colorSampler: "eyedropper.halffull"
        case .ruler: "ruler"
        case .remove: "eraser.line.dashed"
        case .healingBrush: "bandage.fill"
        case .patch: "rectangle.dashed.and.paperclip"
        case .contentAwareMove: "arrow.up.and.down.and.sparkles"
        case .redEye: "eye"
        case .colorReplacement: "paintpalette"
        case .mixerBrush: "paintbrush"
        case .patternStamp: "checkerboard.rectangle"
        case .backgroundEraser: "eraser.fill"
        case .magicEraser: "wand.and.sparkles"
        case .pen: "pencil.tip"
        case .freeformPen: "scribble"
        case .curvaturePen: "point.topleft.down.curvedto.point.bottomright.up"
        case .addAnchorPoint: "pencil.tip.crop.circle.badge.plus"
        case .deleteAnchorPoint: "pencil.tip.crop.circle.badge.minus"
        case .convertPoint: "point.3.connected.trianglepath.dotted"
        case .pathSelection: "cursorarrow"
        case .directSelection: "cursorarrow.click"
        case .hand: "hand.raised"
        case .rotateView: "rotate.right"
        case .zoom: "magnifyingglass"
        }
    }

    public static func tools(in group: Group) -> [ToolID] { group.tools }
}
