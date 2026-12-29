# Interface

Read this before changing anything in `Sources/ChromaUI` outside the tool and commit path: scenes, menus,
panels, dialogs, the workspace chrome, preferences, or the look of a control. It does not cover how tools and
commands edit the document ([Editing](editing.md)) or how the canvas image is drawn ([Rendering](rendering.md)).

`ChromaUI` and `ChromaApp` are main-actor by default (`Package.swift`, `.defaultIsolation(MainActor.self)`).

## Where things are

| Folder in `Sources/ChromaUI` | Holds |
| --- | --- |
| `App/` | Scenes (`ChromaScenes.swift`), the app delegate, File-menu flows (`DocumentActions.swift`), the [Start window](#start-window), the debug self-test |
| `App/Commands/` | The menu bar (`ChromaCommands.swift`, `TypeCommands.swift`, `PixelAspectRatioMenu.swift`, `ExportSlicesItem.swift`), the rules its items share (`MenuItems.swift`) and what it shows that isn't observable (`MenuWindowState.swift`) |
| `App/Printing/` | File ▸ Print and Page Setup (see [Printing](files.md#printing)) |
| `App/Performance/` | Signposts, the main-thread monitor, the energy meter, the responsiveness probe and its documents |
| `Session/` | `AppModel`, `EditorSession` and its core extensions, `DialogRequest`, the profile library, gate and Color Settings (see [Color profiles](#color-profiles)) |
| `Canvas/` | `CanvasNSView` (input and the Metal view), `CanvasPicker`, `SelectionPreview`, the path and tool overlays, rulers, grid, the Performance HUD, pointer publishing, view preferences |
| `Workspace/` | A document window's layout: options bar, tool palette, panel dock, status bar |
| `Panels/` | Every dock panel, the AppKit Layers list and Properties host, preset stores, and the session extensions panels need |
| `Settings/` | The Settings window and its General, Performance and Color panes (`SettingsWindow.swift`), and what General edits (`GeneralPreferences.swift`) |
| `Dialogs/` | Sheets for New Document, image and canvas size, filters and adjustments, Layer Style, Assign and Convert to Profile, ink colors and export. Also document templates, the Units & Grid settings pane (`GridGuidesPreferences.swift`) and the Color Settings window |
| `Components/` | Shared controls (numeric fields, sliders, color pickers, the profile picker, curves, levels, their point pickers, gradient editor), `InterfaceColors`, `Units`, image sampling for thumbnails |
| `TextEditing/` | The inline text editor the Type tool opens, and the type settings it publishes to Properties (`EditedTypeStyle.swift`) |
| `Theme/` | Aurora tokens and button styles |

The Type options and the Character panel share `FontFamilyPicker`. The picker prefetches a shared Core Text
catalog and its specimens off the main actor and refreshes on font registration changes. The popover uses
dock-style tabs and flyout rows. Tab navigation shows focus outlines, and pointer input clears them.
The macOS tab lists faces from the system library, including Apple's supplemental fonts. Installed lists
faces registered from other locations. Rows preview an upright face closest to regular weight, and the style
control selects the specific PostScript face.

`EditorSession` is split across `EditorSession+*.swift` files in `Session/`, `Panels/` and `TextEditing/`.
Search `extension EditorSession` across the whole module before deciding an operation does not exist.

## Scenes, sessions and the app model

- `ChromaScenes` declares three scenes: the Start window (`Window`, shown when no document is open), one
  `WindowGroup` window per document, addressed by the session's UUID, and the Settings window. Native window tabs work.
- `DocumentWindowPlacement` decides whether a new document window joins the front one as a tab, fills the screen or
  stays where macOS put it. AppKit tabs a window whose `tabbingMode` is `.preferred` whenever it comes back on
  screen, so a window opened apart is `.automatic`.
- `AppModel` is the app-wide state: open `sessions`, the `activeSession` menus act on, the active tool, tool
  options, colors and swatches (`swatches` is the colors of its `SwatchStore`). The active tool ID is shared. Read options through `EditorSession.options` so
  native CMYK gets its session-specific settings.
- `EditorSession` is one open document and is what views read. It is put in the SwiftUI environment; panels
  take it with `@Environment(EditorSession.self)`.
- A document-less `AppModel.startSession` hosts dialogs shown from the Start window (File ▸ New with nothing
  open). It is never in `sessions`.

### Start window

`ChromaScenes` places the resizable Start window in the display's visible area when General ▸ New windows
fill the screen is on. The minimum content size accommodates the smallest `NewDocumentDialog`. The window closes
when a document opens and returns when the last one closes.

- `StartView` owns navigation and the sheet. The stored selection `recent` opens Home with Quick start and
  recent files. `recentFiles` opens just the gallery, `templates` opens the catalog, and a project UUID
  opens that project. An unknown value or missing project returns to Home.
- After half a second of reading a file, Start and the active document's status bar show the filename and
  progress indicator. The notice clears when the read finishes or fails, and pauses during page selection.
- `StartTemplates` and `QuickStart` draw on `TemplateCategory` and `DocumentTemplates`. A choice goes through
  `DialogHost` to the New Document sheet. Built-ins set the size, units, resolution and pixel aspect ratio.
  Saved templates also supply mode, depth, profile and background. `TemplateCard` draws a template in both places.
- `StartRecents` filters and sorts the displayed URLs without changing the order in `RecentDocuments`.
  `StartProjects.swift` holds the project browser and shared gallery controls. The layout preference
  applies to both browsers. Project links and folders live in `ProjectLibrary`. ⌘F focuses search in
  Templates or a populated recent file gallery.

### New Document

`NewDocumentDialog` owns the settings. Every part of the sheet reads and writes them, so the canvas, the gallery and
the fields can't disagree. The sheet takes its size from the window it opens on, between `minSize` and `size`.

- `NewDocumentStage` draws the document's proportions and background on the Start window's painting, with its
  measurements in the chosen unit. Any edge or corner resizes it, and ⇧ keeps the proportions. `CanvasResize` turns a
  drag into round numbers in that unit. The fields do the same from the keyboard, so VoiceOver skips the canvas.
- The gallery shows one category, or matches from all of them during a search. A card stays selected while the
  settings match its template.
- Width, Height and Resolution set `followsOtherChanges`, so a template or a drag replaces a number still being typed.
- `NewDocumentControls.swift` has the field-shaped menus, the orientation control and the background swatches.

## The observation rule

`EditorSession.document` is deliberately not observed: tools write it on every brush dab. A SwiftUI `body`
must never read `session.document`. Read the narrowest observable that answers the view's question:

| The view shows… | Read | Notes |
| --- | --- | --- |
| A Layers-panel row, or the active layer's summary | `session.layerRows` (`LayerRowsModel`) | One observable `LayerRowModel` per row holding an `Equatable` `LayerRowState`; a commit rewrites only rows that changed. AppKit views take changes from `addListener`. |
| A Paths-panel row, or what the Paths footer, menu and dialogs enable | `session.pathRows` (`PathRowsModel`) for rows; `session.pathAvailability` for reasons | `pathRows` refreshes with `layerRows` and returns at once when the paths, active path and canvas size are unchanged, so a stroke costs one comparison. SwiftUI reads its `summary`; the AppKit list takes changes from `addListener`. |
| Which contours Path Selection has selected | `session.selectedContours`; `contourOperation`, `contourOperationReason` and `mergeContoursReason` for its controls | Written when the settled selection changes, never during a drag. Undo and Redo of an operation keep it. |
| What Edit ▸ Transform acts on | `session.pathTransform` (nil: the layers); `transformTitles`, `layerTransformReason`, `turnReason`, `flipReason` and `transformAgainReason` for its items | Written when the answer changes, never while a path is dragged. |
| The zoom percentage | `session.viewSummary.zoom` | `viewport` changes on every pan frame. `ViewSummary` holds zoom, whether the view is rotated, and the zoom limits; it has no view size or angle. |
| The Rotate View angle | `session.viewRotationDegrees` | Only the Angle field observes the signed angle in degrees. |
| Whether a View-menu item or zoom button is enabled | `session.viewLimits` | Changes only at the zoom limits or when rotation starts or ends. |
| Whether a command is available, and why not | `session.availability` | Answers from the live document but observes only `menuFacts`, which is written when an answer changes. The reason string is the disabled control's help tag. |
| Whether a layer can align or distribute | `session.layerAlignmentReason` | Reads the selected reference and `menuFacts.layerAlignment`, which records content presence and position locks on structural changes. The action measures exact raster bounds. |
| The settings of type being edited on the canvas | `EditedTypeStyle.shared.style(of:in:)` | The row model follows commits, so the inline editor publishes here: the paragraph's settings with its box size and those of the letters at its selection or caret. Typing inside one style doesn't write it. |
| Undo / Redo enabled | `session.undoRedo` | Titles ("Undo Brush") are set on the AppKit menu items by `UndoMenuTitles`, so a commit does not rebuild the menu bar. `historySummary` has the names; `historyRevision` drives the History panel's list. |
| The History panel's snapshots | `session.snapshots` | Written only when a snapshot is added, renamed or deleted, so a step doesn't render their rows. A row holds a snapshot's name and ID, never its document, so deleting one frees its pixels. |
| The pointer position | `session.pointerLocation` in SwiftUI; `session.pointerFeed` in AppKit | `pointerLocation` is throttled to at most 30 Hz during movement, deduplicated by pixel, and cleared immediately on exit (`PointerPublisher`). `pointerFeed` is unobserved and gets every position; the status bar's AppKit readout draws from it. |
| Whole-document structure (dialogs, rarely) | `session.snapshot` | Observes `structureRevision`: refreshes on commits, undo/redo and layer changes. |
| The document's profile, where it came from, and what color controls mean | `session.layerRows.document.profile` (`DocumentProfileFacts`) | Part of the `Equatable` `DocumentSummary` (with size and resolution), written only when it changes: a new profile, mode or depth, or a familiar name once the catalog publishes. Its `interface` value previews control colors. |
| The catalog profiles a picker lists | `app.profileLibrary` (`ProfileLibrary`) | Resolved once off the main thread; `options` and `isReady` change when resolution finishes, `options` when a file is located. |
| The Ruler's measurement, Slice Select's selected slice | `RulerTool.readout`, `SliceSelectTool.selection` (through `session.rulerTool`, `session.sliceSelectTool`) | Written when a gesture ends and at most 30 times a second during a ruler drag. |
| A picture of the document (Navigator, Histogram) | `CompositeRevision(session)` with `CompositeSampler` | Refreshes use `CompositeRevision` (session, pixel and structure revisions). The sampler debounces updates and calls `Compositor.panelPreview` off the main thread, keeping the encoded sample buffer (`preview`) beside the display image. |
| The histogram in an adjustment's editor | `AdjustmentSource` | Reads the image going into the adjustment, so it doesn't depend on the settings. `refresh` takes a `CompositeRevision` and reads off the main thread with `HistogramReader`. |
| A layer or mask thumbnail | The row model's `thumbnails` | Rendered off the main thread and cached by tile versions and mask revisions (`LayerThumbnail.swift`, `ImageSampling.swift`). A vector mask's is drawn from its outline at thumbnail size and follows only the mask's revision and the canvas size. A Gradient or Pattern Fill layer's is drawn from its settings without the masks, and follows only the fill, the canvas size, the mode and the profile. |
| The window's edited dot | `session.isDirty` | Written only when it flips. |

Zoom controls report device pixels per document pixel. `CanvasNSView` updates the session's backing scale
when the window or display changes, and `ViewSummary` converts the point-space viewport for display. Actual
Pixels sets the corresponding 1:1 scale. A trackpad rotation within half a degree of level snaps level after
the gesture settles, around the same document point. Rotate View shares the Hand slot (Shift-H) and pivots
around the center of the canvas view. Shift snaps to 15°, and Escape restores the starting angle. The Angle field
accepts −180° through 180° and Reset Rotation returns the view to 0°. View rotation leaves document history untouched.

For a 32-bit document the status bar includes an Exposure field from −10 to +10 stops. View ▸ Reset
Exposure returns it to zero. Each document window or tab keeps its value while open, including
across depth changes. The field is hidden at other depths. Exposure is transient view state on
`EditorSession` and never enters the document or its history.

The Navigator's view rectangle legitimately reads `viewport`, and the Info panel legitimately follows the
pointer; the rule is to keep event-rate state out of *unrelated* view bodies. For feedback that must track
every event, use an AppKit view or layer fed outside observation, as the status-bar readout, the canvas
overlay (`session.onOverlayInvalidate`) and the grid do.

For a tool with a single brush outline, `CanvasNSView.updateBrushOutline` updates just the
pointer and pressure marks. A change of tool, a sampling crosshair or another overlay item
requires the full refresh. Gestures apply their viewport synchronously. The queued observation
callback skips a viewport already applied to the renderer, overlay, text editor and rulers.

**Canvas view aids.** View ▸ Extras (⌘H) gates the grid, guides, smart guides, slice and sampler marks,
artboard outlines, selection edges, passive path geometry, and hovered bounds for one window. The individual
show settings keep their values. Turning a show setting on also enables Extras in that window. Rulers, the
Pixel Grid, active tool controls, and the marks needed by the Slice, Slice Select, Color Sampler, and Artboard
tools stay available. The Info panel reads the document's samplers independently of canvas visibility.

View ▸ New Guide… uses the ruler unit and the canvas size and resolution from `layerRows.document`. It uses
the same `EditorSession.addGuide` mutation as a ruler drag. A position can lie beyond the document edge,
and creating a guide reveals guides. Guide locking disables the menu, dialog request, and shared mutation.

**Why some panels are AppKit.** The Layers list (`LayersList.swift`, an `NSTableView` with hand-laid-out cells
in `LayersListCells.swift`), its header (`LayersHeaderBar.swift`), its context menus (`LayerMenus.swift`) and
the Properties panel's frame (`PropertiesPanelAppKit.swift`) and the Paths list (`PathsPanelList.swift`,
`PathsPanelCells.swift`) are AppKit because selecting a layer or finishing
a stroke through SwiftUI costs main-thread layout work on a large document. Their SwiftUI wrappers
(`LayersPanel.swift`, `PropertiesPanel.swift`, `PathsPanel.swift`) observe nothing. Shared AppKit controls are in
`PanelControlsAppKit.swift` and `LayersListControls.swift`. Both versions of a control read the same
tokens to stay visually identical.

Command-clicking the active layer out of a multi-selection activates the nearest selected row in
the Layers panel. Ties go to the row above it. When all remaining selections are inside collapsed
groups, the first selected layer in document traversal order becomes active.

Wrap new main-thread work in the `PerfSignpost` categories (`input`, `commit`, `panels`, `overlay`) and check
it with View ▸ Show Performance HUD. `CommitObservationTests` and `ResponsivenessTests` assert which models a
commit writes.

The HUD and responsiveness probe install a drawable presentation callback only while measuring.
Paint timestamps travel with the published pixels through preparation. Pan timestamps follow the
viewport used for the draw. The HUD counts displayed frames, including refinement frames, and
updates latency only when the frame carries an input. See [the probe](../testing-and-diagnostics.md#responsiveness-probe-scriptsprobesh-passes-keyvalue-arguments-through).

## Menus, commands and dialogs

- `ChromaCommands` builds the menu bar. Items act on `AppModel.activeSession`. An item
  that cannot apply is disabled; its reason comes from `EditorSession.Availability`
  (`Session/EditorSession+Availability.swift`), which is also where a color-mode gate becomes visible
  (`InkOperation.reason`), and `disabledMenuItem(because:)` shows it. Inside a menu that has a help tag itself, also an
  empty one from `disabledMenuItem(because:)`, an item's reason shows only with `keepsHelpInMenuWithHelp()` after it.
- Put every item that needs a document inside `DocumentItems`, which disables them all when `commandTarget` finds
  none (no document in front, or a dialog open on it). Items outside it are app-wide, or take text first
  (`textEditingMenuItem`, Undo, Redo). `MenuBarTests` lists the app-wide items and fails for any other item that is
  enabled without a document.
- A title ends in "…" only when the item asks for something before it acts.
- Text focus and what the text can do, full screen, the tab bar and a tool's unfinished edit are state that SwiftUI
  can't observe. Menus read them from `MenuWindowState`, which copies them after each event and writes only when an
  answer changes. Deselect, Reselect, Grow, Similar, Crop, Reveal Selection, Hide Selection, Select and Mask
  and Modify can run while a color match or a released selection gesture is pending
  (`MenuWindowState.pendingSelectionMatch`). They finish the edits first and then check the selection. The options bar's
  Select and Mask button shares the menu's availability rule. `activeDialog` checks the finished selection
  before presenting Select and Mask or Modify.
- `TextResponder` is the one rule for when typing goes to text: an AppKit text view or the inline type editor has the
  keyboard. Undo, Redo, Cut, Copy, Paste and Select ▸ All then act on that text and never on the document. For
  the inline editor they follow its own undo steps, its selection and whether the clipboard has text (`TextActions`),
  which its context menu shares.
- SwiftUI re-evaluates `Commands` lazily, so `MenuRefresher` keeps items current for keyboard shortcuts, and
  `TextEditingKeys` lets ⌘A ⌘C ⌘X ⌘V ⌘Z ⇧⌘Z reach focused text first.
- Help ▸ Keyboard Shortcuts lists the tools' keys from `ToolKind`, then every menu item with a shortcut, which
  `ShortcutCatalog` reads from `NSApp.mainMenu` when the dialog opens. A new menu shortcut needs no entry. Keys that no
  menu item has (Start, canvas, tools, panels, Select and Mask) are in `ShortcutCatalog.keys`: add an entry with the
  handler, and a case that presses it to `ShortcutCatalogTests`, which fails for an entry it doesn't know.
- Two items must never share a shortcut. Of two that do, AppKit can leave the key off either, so the menus may not show
  the clash. `MenuShortcutAudit` finds it by comparing who holds each key with and without a document. `MainMenu`
  gives the system's Minimize ⌃⌘M, because Curves has ⌘M.
- Never change an item's shortcut from an `NSMenu` notification. AppKit can post one while it holds the lock that the
  change takes, and the app freezes. Wait for the run loop's next turn, as `MainMenu` does. Titles are safe.
- A dialog is requested by setting `session.activeDialog` to a `DialogRequest` (a `lead (contract)` file).
  The shell presents `DialogHost(request:)` as a sheet; the host builds the dialog's view. Shared frame and
  live-preview plumbing is in `DialogChrome.swift`. What a dialog shows on the canvas ends when `activeDialog` changes,
  not in `onDisappear`: SwiftUI may not call that for a closed sheet, and calls it only after the closing animation.
  A dialog that edits the document itself (Layer Style, Global Light) gives the session `revertDialogEdits` for this.
- `openLayerStyle` finishes pending tool edits once nothing refuses the dialog. `LayerStyleEditor` copies the layer's
  style when it is made and writes the copy back whole, so an edit that lands later would be undone in part. It writes
  only what was changed in the dialog, so OK leaves the layer's other values as they are by then, and Cancel does too.
  A conversion that is already running can still finish while the dialog is open. The editor's reasons follow the document
  for that. It writes no value the document refuses, and OK records no step for one, so an adjustment layer keeps a style
  that came with a file.
- File flows (open, save, export, close with unsaved changes) are in `DocumentActions.swift`. Writes run off
  the main thread on a value copy of the document; see [Files](files.md).
- Open, Finder and Open Recent queue multipicture files through `DocumentActions`. [`RasterPagesDialog`](../../Sources/ChromaUI/Dialogs/RasterPagesDialog.swift)
  selects the first row and opens the selection with Return. Escape cancels that file. The next chooser waits
  for the current decision. Rows request thumbnails at display size on a serial worker only while visible.
  The sheet attaches to a window when one is available and opens in a panel otherwise.
- The status bar shows temporary messages from `session.showMessage(_:)` and file progress from
  `AppModel.openingMessage`, which also appears in [Start](#start-window). Failures that need a
  decision use sheets and alerts from `DocumentActions`. A running profile or mode conversion shows a spinner
  there; when it runs on the cancellable conversion worker the status bar offers Cancel and Esc on the canvas
  cancels it (`EditorSession.cancelRunningConversion`).
- App-wide preferences are in the Settings window (Chroma ▸ Settings…, ⌘,): a SwiftUI `Settings` scene with one
  toolbar tab per `SettingsPane`. Panes apply changes live to the same stores the menus use and lay out with
  `SettingsGrid`, `SettingsRow` and `SettingsNote`. `AppModel.showSettings(_:)` opens it at a pane, as View ▸ Grid &
  Guides… and the Properties panel do. A number that does harm when it is half typed, such as History steps, sets
  `NumericField.appliesWhileTyping` to false.
- Color Settings is its own `NSWindow` with a frame autosave name, applied live.

## Color profiles

The interface for the profiles in PrismColor's catalog (`PrismColorCatalog`). Read
[Pixels and color](pixels-and-color.md) for what the engine does with them.

| Piece | Where | Role |
| --- | --- | --- |
| `ProfileLibrary` | `Session/ProfileLibrary.swift` | Builds one `CatalogResolver` and resolves every catalog entry, plus each generated entry's linear-light variant, off the main thread, once (`load()`), searching only ColorSync's profile folders, and adds the press profiles Chroma ships. Publishing sets `options` (`[ProfileOption]`, with the Chroma profile values the commands take) and `isReady`, and refreshes every open session's `layerRows` so documents show familiar names. Before then `optionNow(_:)` resolves one entry synchronously: a generated, macOS or included profile, or a press entry through the file Color Settings remembers. `locate(_:at:)` checks a file the person chose, remembers it and replaces the entry in `options`; Forget in Color Settings calls `reload()`. `load(file:)` and `adopt(_:)` list profiles outside the catalog (a loaded file, a saved template's own profile) under Other Files. |
| `IncludedPress` | `Session/IncludedPress.swift`, `Resources/PressProfiles/` | Four CMYK press profiles in the app bundle: coated (FOGRA39), uncoated (FOGRA47), web coated (FOGRA45) and newspaper (IFRA26). They are basICColor's public files, byte for byte, under the zlib/libpng license in the same folder, which must stay with them. Their `included.…` IDs are permanent and work as Color Settings defaults. |
| `ProfileGate` | `Session/ProfileGate.swift` | The single decision (`decide`) for New Document (`create`), Assign and Convert: the mode route the session supports, then `profileCapability` with the resolution, then the `WorkingColorProfile.requireRGB`/`requireGray` checks the session and document run. Assign is checked at the document's mode and depth; Convert at the profile's mode and the closest depth it supports (`destination`, so CMYK clamps 32 bits before the capability check). Returns `allowed` or a short row reason with the engine's full reason. `isCurrent` matches mode and ICC digest. |
| `ProfilePicker`, `ProfileListModel` | `Components/` | A pop-up button that opens a searchable, sectioned list. Every entry for the mode is listed, except a press profile that only other software installs (`installedOnly`) when this Mac lacks it and no located file was remembered; a disabled row shows its short reason, with the full reason as help and VoiceOver hint. Within each color model, sections with a usable profile come first; press profiles group by printing condition, and a condition with one profile joins Other Presses unless it is a standard `pressTitle` names. Rows that need a file offer Locate… or Choose File. Up and Down move from the search field, Return chooses or locates. |
| Assign / Convert dialog | `Dialogs/ProfileDialogs.swift` (`DialogRequest.colorProfile`, also `.inkProfile`) | One dialog for RGB, Grayscale and CMYK. Assign opens on the entry whose bytes match the document. Convert lists all three models with the document's first, opens on the Color Settings default for the document's model (its linear-light variant at 32 bits), offers the four intents and black point compensation preselected from Color Settings, and says when the mode or depth changes. OK is disabled with the gate's reason or when the selection is the current profile, and reads the selection when pressed: a `.defaultAction` shortcut can keep the action closure it was first given, so an action must not capture values computed in `body`. |
| Dispatch | `Session/EditorSession+ProfileCommands.swift` | `profileCommandReason` disables Assign and Convert in the Edit menu, the status-bar menu and Properties while a conversion runs and for Bitmap, Lab and 32-bit Grayscale (`ProfileGate.unmanagedReason`). `assignProfile` and `convertProfile` decide again on the live document, return when the option `isCurrent`, then call the existing session commands (`assignRGBProfile`, `convertGrayMode`, `convertInks`, …). `changeMode` (Image ▸ Mode, Properties) supplies the Color Settings profile and options when a mode change needs a destination. |
| Color Settings | `Session/ColorSettings.swift`, `Dialogs/ColorSettingsWindow.swift` (Edit ▸ Color Settings…, ⇧⌘K) | Default catalog entry or included press per model (`factoryProfiles`: sRGB, Generic Gray Gamma 2.2, Generic CMYK), intent (Relative Colorimetric by default), black point compensation (on by default), and located files. Its pickers list catalog entries and included presses only, with no Load Profile File…. |
| Document facts | `DocumentProfileFacts` in `Panels/LayerRowModels.swift` | The profile's familiar catalog name when its bytes match an entry (`ProfileLibrary.familiarName`), else its ICC description. The status bar's profile name (a menu with Assign, Convert and Color Settings) and the Properties Canvas section's Profile pull-down, with an Assumed or Untagged note. |

Open (`AppModel.open`) reads a file with the reader's own assumptions ([Files](files.md)), then
`AssumedProfiles` substitutes the Color Settings default for the mode only when the profile is
assumed, its digest matches that mode's reader default (sRGB, Generic Gray Gamma 2.2, Generic CMYK), and the
default is available and passes the open check. Device codes stay; embedded profiles are never replaced. Paste and
Place keep the source's reader assumptions ([Paste, Place and clipboard
precision](files.md#paste-place-and-clipboard-precision)) and take intent and black point compensation from Color
Settings.

New Document keeps its selection valid: `NewDocumentProfileChoice` tries the current choice, its linear-light
variant, the Color Settings default, that default's linear-light variant, then the first entry the gate allows at
the new mode and depth. Leaving 32 bits returns to the encoded profile. 32-bit Grayscale, Bitmap and Lab show the
profile control disabled with the reason.

What a color control's numbers mean is `InterfaceColors` (`Components/InterfaceColors.swift`): numbers in the
working profile in RGB documents; sRGB in managed Grayscale, encoded into gray codes where they enter the document;
working numbers projected into the mode in Lab, Bitmap and 32-bit Grayscale; sRGB with no document and in CMYK
pickers. Its `stored` form displays existing device codes and carrier values.

Managed Grayscale encodes at each entry point with `Document.grayCodeFromInterface`.
`EditorSession.foregroundColor` and `backgroundColor` encode the app's picks on read and turn sampled device colors
back into picker values on write. Fill, Stroke, Fill Path, Color Range, shape colors, Solid Color and Gradient Fill layers, the canvas
fill and new artboard colors encode where they run. `GradientPaint` (`GradientTool`) encodes custom stops before
interpolation and takes the session's encoded foreground and background. `StoredColorPicker`
(`Components/ColorPickers.swift`) holds an sRGB draft while a well edits a stored color, writes only changed colors
as gray codes, and keeps the device channels on an alpha-only edit. The ICC policy is in [Grayscale working
profiles](pixels-and-color.md#grayscale-working-profiles).

A surface that shows a document's color presents the numbers as the canvas does, through `InterfaceColors.preview`,
`previewCGColor` (the AppKit chips) or `previewImage`: tagged with the profile when the canvas tags it, through the
canvas's display conversion otherwise (`WorkingColorProfile.displayColor` and `displayImage` in
[`ProfileDisplayColor.swift`](../../Sources/ChromaCore/Foundation/ProfileDisplayColor.swift); see [RGB and Grayscale
presentation](rendering.md#rgb-and-grayscale-presentation)). Pattern previews (`PatternPresetStore.preview`) tag
their profile-free samples directly when `taggedSpace` allows. In a native CMYK pixel target, paint chips show the
ink recipe's press preview. Stored colors keep their numbers when another document becomes active; only how they
are shown follows it.

SwiftUI wells and pickers read the `documentColors` environment value. Its host sets it: the Properties editors,
document dialogs (`DialogHost`) and panels to the `stored` form; the Fill, Stroke, Fill Path and Color Range
dialogs, the Color Picker and the shape tool's options to the paint form; New Document to the mode and profile
chosen in the dialog. Chrome colors (grid, guides) keep the sRGB default. `PickerImages` caches managed picker
squares by `InterfaceColors` and hue and hue strips by `InterfaceColors` and orientation, so a drag inside the
square draws no new image; an `isSRGB` document uses SwiftUI's own drawing. When the engine cannot present a
profile, previews fall back to the system conversion of its RGB space and the failure is logged once per profile
(`InterfaceColors.failedProfiles`).

A Swatches panel swatch is an sRGB color: RGB, Lab, Bitmap and 32-bit Grayscale documents convert it into the working profile when used
(relative colorimetric with compensation) and back to sRGB when added (`InterfaceColors.fromSwatch`, `toSwatch`). In
a native CMYK pixel target, using one separates it into an ink recipe (`EditorSession.setInk(separating:target:)`)
and adding one stores the recipe's press preview (`AppModel.useSwatch` and `foregroundSwatch`, `Panels/SwatchesPanel.swift`).

The color picker and Solid Color properties share an `HSBDraft` between the numeric fields and the square and
strips. Hue survives gray and saturation survives black, even though the corresponding RGB value stays the same.

The Color panel (`Panels/ColorPanel.swift`) edits the same swatches with the square and hue strip or with a slider
and number per channel in RGB, HSB, Grayscale, CMYK or Lab. `ColorModelConverter` (`Components/ColorModels.swift`)
gives the numbers the document's meaning: RGB and HSB are the swatch's own numbers, K goes through the document's gray
profile, Lab is the D50 value the Color Samplers read, and CMYK uses the document's profile or the Color Settings
default. Without a profile the CMYK mode is disabled and says why. The panel keeps the numbers being edited as the
source until the swatch changes from elsewhere, so rounding in the swatch never moves the other numbers, and Lab
numbers the document can't hold stay as typed above a note that the swatch is clipped. `ColorModelConverter.for(_:)`
returns the same converter while the profiles stay the same; it holds the compiled transforms and the sliders'
gradients, so a drag compiles nothing and redraws only the gradients that changed.

Recent colors are sRGB like swatches. An edit that lays a paint color down hands that color to the commit
(`ToolContext.commit(_:painting:)`) or runs inside `EditorSession.recordingPaint`, and the color joins the row only when
the edit made a history step (`Panels/EditorSession+ColorPanel.swift`).

CMYK paint colors are edited as inks. For a native recipe, `DialogHost` presents `SampledInkDialog`, which resolves
a pending sample off the main thread before showing `InkColorDialog` (`Dialogs/InkDialogs.swift`). That dialog
edits plate percentages with the Color panel's `ColorChannelRow` and gradients, and shows the press preview of the new
ink above the one it opened with. Its fields have the decimals to name every code of the document's depth, and an ink
the person doesn't change keeps its code. Convert sRGB separates a hex color through the document's profile and reports
`CMYKProfile.gamutDistance` for the quantized recipe. The threshold and policy are in [Native inks and ICC
profiles](pixels-and-color.md#native-inks-and-icc-profiles).

### Sampler and Info readouts

The Info panel (`InfoPanel` in `Panels/ViewPanels.swift`) shows one `SamplerReading` at the pointer and one beside each
Color Sampler (`Panels/ColorSamplerReadings.swift`). Channels, hex, Lab, opacity and swatch all come from the same
full-resolution sample.

- `SampleReader.read` averages an area of the merged image when Sample All Layers is on (the default), and otherwise
  of the active layer's own pixels, without its opacity, mask and effects. A layer without pixels gives no reading and
  the panel says so.
- CMYK reads inks as C M Y K percentages, with a swatch previewed through the document's press profile. Exact 16-bit
  documents show straight UInt16 codes and alpha (`Compositor.meanCompositeColor` for the merged image). Others show R G B
  (0–255, four decimals at 32 bits), or K % in Grayscale and Bitmap. Only RGB documents show hex.
- `PointerReading` reads the single pixel under the pointer while the panel is on screen. It runs one read at a time off
  the main actor, keeps only the newest position waiting behind it and drops a result that position has replaced. The
  coordinates and the color are published together.
- `ColorSamplerReadings` refreshes off the main thread when the composite revision, the sampler positions, Sample Size
  or Sample All Layers change; a newer request discards an older result.
- Except in Bitmap, a reading has a PrismColor Lab readout (`SamplerReading.labTransform`); in a Lab document Lab is its
  channels. [Pixels and color](pixels-and-color.md) owns the Lab readout policy.

Print size follows the ruler unit. Pixels and percent have no printed length, so there it follows the resolution unit:
inches for pixels per inch, centimeters for pixels per centimeter.

### Artboard controls and labels

The options bar (`ArtboardControls`) edits the board that is active or holds the active layer. With no such board it
sets what the next new one will be. Properties (`ArtboardProperties`) shows its Artboard section when the board itself
is active. What their menus mean and how the background is edited are in `Components/ArtboardChoices.swift`, so the two
read the same. Choosing Other opens the color well's picker (`isPresented`), and a color committed from the well makes
the fill a custom color, so the menu reads Other. Custom changes no size. `EditorSession.customSizedArtboards`
remembers it for both menus.

The section's X, Y, W and H are in the ruler unit and always land on whole pixels (`NumericField.snap` then shows the
pixel's own number). A number waits for the end of its edit, like the options bar's, and goes to the board it was typed
for when another layer is selected first. The section reads `PropertiesState.Content.artboard` and
`layerRows.document`, which change once per finished edit and not during a drag.

The Layers panel uses the Artboard tool icon on board groups. `CanvasOverlayView` draws the visible board
outlines and names in AppKit for every tool. The Artboard tool adds handles using the same canvas overlay.

### Brush tip

`BrushTipButton` (`Workspace/OptionsBar+BrushTip.swift`) is the first of the `BrushControls` every brush tool shares. It
shows the tip and opens `BrushTipOptions`, which edits the active tool's own `BrushSettings` through the same key path
as the bar. `BrushPicture` draws the tip and the sample stroke with the brush's own kernels (`BrushPreview`, in
[Editing](editing.md#brush-tips)) at a fixed size, and redraws them only when they would look different.
`BrushTipDial` turns the tip by dragging and changes its roundness by the handles on its short side. Angles read
counterclockwise, like the other angle dials, while the stored angle runs clockwise because the page's y points down.

`CanvasOverlayView` draws the pointer's outline from the tool's diameter and `brushOutlineShape`, turned and stretched
with the view. Moving the pointer moves that layer and rebuilds its path only when the shape changed.

### Layer bounds on hover

The Move tool's gear menu (`Workspace/OptionsBar+MoveSettings.swift`) holds three app-wide settings in
`MovePreferences` (`Canvas/MovePreferences.swift`). Show Layer Bounds on Hover outlines, while the Move tool
waits for a click with Auto-Select on, what that click would select. It is hidden during a drag, a pan, a guide
drag, type editing and a pending transform. Show Hover Bounds from Layers outlines the layer under the pointer in
the Layers panel (`LayersListController` calls `CanvasNSView.setLayersPanelHover`) with any tool. A group's outline
is the union of its visible descendants' content bounds; an artboard's is the board.

`CanvasHoverBounds` runs on every pointer move. It returns at once unless the document pixel under the pointer,
`documentRevision`, the Layer/Group choice or a setting changed. A target's bounds are scanned off the main
thread (`MoveTargeting.contentBounds`) the first time it is hovered in a document revision, and the outline
appears when they arrive; later hovers read the cache. The overlay updates only when the outline moves, and
draws it on its own shape layers (`BoundsMark`: an accent line in a light halo, half-point aligned when
unrotated), so hovering never repaints the overlay. Expand Layer Group on Click is in
[Editing](editing.md#move-tool-targeting).

### Vector masks

`Session/EditorSession+VectorMasks.swift` holds the commands: add one that reveals everything or one from the active
path, delete, enable, link, rasterize, and load the shape as a selection. Layer ▸ Vector Mask, the row's context menu, its
thumbnail, the Vector Mask section of Properties, Make ▸ Mask and the Paths footer all run them.
`Availability` (`addVectorMask`, `addVectorMaskFromPath`, `editVectorMask`, `rasterizeVectorMask`) supplies every reason,
and `MenuFacts.vectorMask` publishes the answers for the active layer. Pixel or transparency locks refuse every change.
A mask made from a path holds its own copy, so editing the path later leaves the mask alone. Its row in the Paths
panel gives its outline to the path tools ([Editing](editing.md#vector-masks-and-the-path-tools)). Rasterize
replaces both masks with one layer mask, so it is refused while either is off: what that one holds would be lost.

Properties shows Density and Feather in each mask section. Density controls how strongly
the mask hides the layer. Feather softens the edge on both sides in document pixels. Each
slider or numeric edit previews live and settles into one history step.

A row shows the layer mask's thumbnail, then the vector mask's: white inside the outline, gray outside. ⌘-click loads the
shape as the selection, ⇧-click turns the mask off or on, and a plain click selects the layer, because a vector mask
takes no paint. A row with both masks narrows their thumbnails, then drops the link symbol, to leave room for the name
(`LayerRowMetrics.nameMin`). The link symbol is the layer mask's; the vector mask's link is in the menus and Properties.

A table passes on its cells' labels and actions to assistive apps, and neither the row view's nor a cell's value. So a
Layers cell's label is the layer's name and kind followed by its states, such as a mask that is off
(`LayersListController.accessibilityCellLabel`).

### Gradient Fill layers

Layer ▸ New Fill Layer ▸ Gradient and the Layers footer's fill menu add the Gradient tool's gradient above the active
layer (`EditorSession.addGradientFillLayer`), with the full layer mask a Solid Color layer gets. A selection doesn't
become that mask.

Properties edits the fill through `EditorSession.updateGradientFill`: a drag writes the settings, redraws the canvas and
is one Modify Fill Layer step at its end. No pixels are made, so the work to handle an event doesn't grow with the canvas.
`GradientEditor`, `GradientStylePicker` and `AngleRow` are the same controls as in Layer Style ▸ Gradient Overlay. The
Presets menu lists the Gradients panel's presets (`AppModel.gradientStore`). Number fields show whole degrees and
percentages, and leave a finer stored value alone until another is entered.

### Pattern Fill layers

Layer ▸ New Fill Layer ▸ Pattern and the Layers footer's fill menu add a layer the same way
(`EditorSession.addPatternFillLayer`), with the selected preset of `PatternPresetStore` at 100% from the canvas's corner.
The Pattern Stamp, the Patterns panel and Fill with Pattern share that choice, and OK in Edit ▸ Fill makes it.
`Document.constrainPatternFill` gives the pixels the document's colors and depth, as Fill with Pattern does. Without a
pattern, or with one larger than `PatternFillPixels.validSize` allows, `EditorSession.fillLayerReason` says why.

Properties edits the fill through `EditorSession.updatePatternFill`. A drag writes only the placement and keeps the pixel
storage the caches know. Choosing another pattern converts its pixels and keeps the placement. The panel names and pictures
the layer's own pattern, which stays when its preset is renamed or deleted. `PatternPicker` is the menu in Fill's dialog
too. An edit first ends a transform or drag on the canvas, then changes only its own setting, so the move stays.

### Blending Options

Layer Style's first page edits a layer's blend mode, Opacity and Fill, its two
[blending groups](rendering.md#blending-groups) and the two switches that let a mask hide effects.
`EditorSession.setLayerBlendingLive` applies them and refuses the last four where effects are refused. Blend Clipped Layers
as Group and Blend Interior Effects as Group stay available on a layer without clipped layers or effects, because people set
them first, and on groups and artboards, which draw them. Copying or dragging a layer's style takes only the effects along,
none of these settings.

### Pattern Overlay

Layer Style's Pattern Overlay page and a Pattern Fill layer's Properties show the same `PatternFillControls`, each with its
own Scale row. The dialog edits one layer live through `LayerStyleEditor`, as it does every effect, and a drag keeps the
overlay's pixel storage. Choosing a pattern gives its pixels the document's colors and depth at once.

During a placement edit, `EditorSession.redrawPattern` sends the canvas a temporary copy that uses
the smooth pyramid when zoomed out or turning a large or enlarged tile. The live document keeps the
exact placement for tools, history and files. Releasing the control or pausing restores the exact
view. Thumbnails compute the same averaged samples across at most four workers.

This effect has no factory settings, because it needs a pattern. A new one gets the preset its saved default names, then
the selected one, then any that can fill a layer (`EditorSession.newOverlayPattern`). With none, the menu items, the list
and `openLayerStyle` refuse it with `newPatternOverlayReason`. A layer that has an overlay holds its own pattern, so it
stays editable without a preset. Make Default saves the settings and the preset's ID, never its pixels. Reset to Default
keeps the layer's pattern when the library lacks that preset.

### Layer clipping

The Layers list toggles the upper sibling when Option is held at a boundary between layer rows
([`LayersListController.clippingLayer`](../../Sources/ChromaUI/Panels/LayersList.swift)).
The row context menu and Layer ▸ Create/Release Clipping Mask (⌥⌘G) perform the same edit,
including in native CMYK documents. Arranging, duplicating or deleting layers preserves the clipping
flags of surviving layers. A clipped layer follows the nearest unclipped sibling below it. The bottom
sibling serves as a base even when flagged. An adjustment’s Properties header shows its clipping
state and the reason when clipping is unavailable. Holding Option when choosing an adjustment in the
Layer menu, Adjustments panel or Layers footer requests a clipped layer in the same history step as creation.
[`EditorSession.addAdjustmentLayer`](../../Sources/ChromaUI/Session/EditorSession+Operations.swift) uses the
new layer’s sibling scope after insertion. Without a usable base there, it creates an unclipped adjustment.
[`EditorSession.clippingMaskUnavailableReason`](../../Sources/ChromaUI/Session/EditorSession+Availability.swift)
supplies the guard and `MenuFacts` publishes active-layer availability.

The Hue/Saturation editor in Properties and the destructive dialog selects Master or a named hue
range above the three sliders. The picker marks edited ranges and is disabled during Colorize,
when the sliders edit Master. Reset restores the entire adjustment.

A Vibrance, Hue/Saturation, Brightness/Contrast or Selective Color layer that keeps an [earlier formula](files.md#adjustment-formulas)
also shows a switch that turns it off. Reset gives such a layer default settings with the current formula, as its help says,
and Undo brings the earlier one back.

A shape's X, Y, W and H in Properties (`ShapeFrameFields`) show `ShapeContent.frame`
([`ShapeFrame.swift`](../../Sources/ChromaTools/Vector/ShapeFrame.swift)): the box of the outline as drawn, with the
layer's transform and without the stroke, and for a line the box between its ends. They use the ruler unit and the
Canvas section's link. `settingFrame` works out each value from the shape the edit started with, so the digits on the
way to a number don't change its proportions or corners. It changes `rect`, which keeps the stroke and corner sizes,
unless the shape is turned, slanted or cubic; then it stretches `transform`, as Free Transform does.
Cubic shapes show bounds, fill, stroke and smoothing in Properties.
`Layer.place` moves a linked mask along and reuses the pixels of a shape moved by whole pixels. A position lock
disables the fields, and `EditorSession.updateShape` refuses the change (`shapeLockReason`).

### Auto and the point pickers

Levels and Curves share [`TonePointRow`](../../Sources/ChromaUI/Components/TonePointControls.swift): black, gray and
white point pickers, Auto, and Reset for the chosen channel. The arithmetic is in
[`TonePoints.swift`](../../Sources/ChromaCore/Adjustments/TonePoints.swift).

- [`AdjustmentSource`](../../Sources/ChromaUI/Components/AdjustmentSource.swift) supplies the histogram and the picked
  colors. For an adjustment layer it reads `Document.inputOfAdjustment`, the document whose composite is what that layer
  receives. For a dialog it reads the committed pixels or mask of the active layer, over the whole layer.
- Auto clips 0.1% of the pixels at each end. With RGB chosen, one pair of points covers the widest range any channel
  needs. With one channel chosen it sets that channel. In Curves the chosen curve becomes a straight line.
- Black and white set the end points of the red, green and blue channels, whichever channel is shown. Gray sets their
  midtones, or one middle curve point, and no end point. A grayscale image or a mask has one channel, so black and white
  set the shared settings and there is no gray picker.
- A pick averages the Eyedropper's Sample Size by coverage, at the source's own precision. A click outside the canvas, on
  a transparent pixel, or on a color that can't become that point shows a message and changes nothing. So does a click
  while a tool other than Crop holds an unfinished edit, because recording the change would finish that edit.
- Each pick is one history step, or one change in the dialog. Picks apply in the order of their clicks.

### Picking on the canvas

[`CanvasPicker`](../../Sources/ChromaUI/Canvas/CanvasPicker.swift) lends the canvas's clicks to a panel or dialog. It
reports presses and drags as document points with their modifiers, shows its cursor, and knows nothing about who asked.
The active tool gets none of those events, its hover feedback is hidden, and its pending state stays as it was.

`CanvasNSView` offers each mouse event to `session.canvasPicker` first. A sheet keeps events from the canvas, so under
one a local event monitor takes them before the window does, and a tracking area follows the pointer. Space-drag and
scrolling still move the view where the canvas can receive them.

A picker ends on Escape, which the tool and the dialog then don't see. It also ends when the active tool, active layer or
front document changes, a dialog opens or closes, the canvas leaves its window, or another picker starts. The controls
that start one call `end()` when they go away. SwiftUI may not call `onDisappear` for the content of a closed sheet, which
is why the picker watches the dialog itself.

### Color Range

[`ColorRangeDialog`](../../Sources/ChromaUI/Dialogs/ColorRangeDialog.swift) reads the composite once, when it opens or
the document changes (`EditorSession.colorRangeSource`). Opening it finishes pending tool edits once nothing refuses it,
except a selection being outlined, which changes nothing it reads. Samples, the pictures and OK all use the same codes. The
matching rule is in [Selection tools](editing.md#selection-tools).

- Three eyedroppers use `CanvasPicker`: one replaces the colors, one adds and one removes. With the first, Shift adds and
  Option removes. The press decides for its whole drag, and a drag that replaces adds what else it passes over. Adding and
  removing start from the color in use. The dialog's picture takes the same presses, with or without an eyedropper on.
- A pick averages the Eyedropper's Sample Size. A press outside the image or on a transparent pixel says so in the status
  bar and changes nothing.
- `ColorRangeModel` works out the results off the main actor, one at a time. Each starts from the newest settings, so a
  slider drag never waits for a value it has left.

[`SelectionPreview`](../../Sources/ChromaUI/Canvas/SelectionPreview.swift) shows a selection that isn't the document's.
`EditorSession.selectionPreview` hands it to the canvas, which draws its edges in place of the selection's outline, or
lays an image over the document: red where nothing is selected, or the mask in gray. The image is one layer in
`CanvasOverlayView` that moves with the view, at most 4096 pixels on its long side. The document, its selection and its
history don't change. The session drops the preview when its dialog closes or gives way to another, and the canvas when it
leaves its window. While another document is in front it is hidden.

## Panels and the dock

`PanelKind` (`Panels/Panels.swift`) is the registry: add a case, a title, an SF Symbol and the view in
`makeView()`. The dock's tab groups, split positions and collapsed state are a `WorkspaceLayout` shared by
every window and persisted. Adding a panel must reconcile layouts already saved on users' machines (see the
migration in `WorkspaceLayout.swift` and `DockWorkspaceTests`): a missing panel joins its default group, Gradients
and Patterns go beside Swatches, and Paths goes beside Layers wherever the user keeps Layers.

The Patterns panel keeps Scale, Opacity and Mode in `PatternPresetStore` for the app run. Fill,
double-click and the panel menus use those settings. Edit ▸ Fill with Pattern uses the selected
preset at 100%, full opacity and Normal. Edit ▸ Fill ▸ Pattern initially selects the panel's preset,
selects the one it filled with, and has its own scale, blend and transparency controls. Native CMYK pixel targets disable pattern fills.

A tab drags within its group, into another, or to the line between two groups to start a new one
(`Workspace/DockTabDrag.swift`). Its context menu and accessibility actions make the same moves. `DockArrangement`
works out every move as a value: each panel stays in exactly one group, a group goes with its last panel, and hidden
panels keep their place. The layout is written once, on the drop. Only `DockDragOverlay` observes a drag, so no panel
redraws during one. `DockDropLayout` finds where a drop lands, so its sizes must match `PanelDock`. The tabs use a
`DragGesture` because `onDrag` lifts a tab after one point of movement, which loses the click of an unsteady hand.
Window ▸ Reset Workspace restores the default arrangement.

The Paths panel (`Panels/PathsPanel*.swift`) lists saved paths, then the Work Path and the active layer's vector
mask in italics; the selected row is `Document.shownPathID`. Click selects, a click on empty space deselects,
⌘-click on a thumbnail loads the path as a selection (⇧ adds, ⌥ subtracts, ⇧⌥ intersects), double-click renames (on
the Work Path it saves it, as Save Path does), and saved paths drag to reorder. The footer and the panel menu run
the commands in `Panels/EditorSession+PathsPanel.swift`; `PathAvailability` uses the engine's observed
`PathOps.PaintAvailability` for Fill Path and Stroke Path. These commands need visible, unlocked layer pixels or a
layer mask and are refused in native CMYK. Load as Selection, Make Work Path and the list commands work in every
mode. ⌥-click on Fill, Stroke, Load as Selection or Make Work Path opens its dialog (`Dialogs/PathDialogs.swift`,
`DialogRequest.path`).

The vector mask's row is named after its layer, follows the active layer and is never selected by itself. It can't
be renamed or reordered. Delete Path runs Delete Vector Mask, with its rules and its history step. Duplicate Path
saves a copy of the outline as a path.

The path tools' options bars offer Make ▸ Mask, which masks the active layer as the footer's Add a vector mask does, and
Make ▸ Shape. The three pens begin with Path | Shape, and Shape replaces Make with
the Fill, Stroke, Width and alignment controls the shape tools use (`ShapePaintControls`). `PathsSummary` keeps the
active path's fill and stroke availability for Make ▸ Shape, which also reads the current shape options and document
mode.

The Swatches panel (`Panels/SwatchesPanel.swift`) shows the groups of `AppModel.swatchStore`. A new swatch joins the
last group, and `AppModel.swatches` reads and writes the colors of every group in order. The panel observes only the
store, so nothing done to a document redraws it. One drop target covers the panel: `SwatchLayout` works out which
swatches a drag is between, so its sizes must match `SwatchGrid`. The context menu moves a swatch without dragging.

The History panel (`Panels/HistoryPanel.swift`) lists the document's snapshots above its steps, in at most half the
space. A click on a snapshot restores it; a double-click renames it. A click on a snapshot or in the steps leaves the keyboard
with the canvas (`CanvasFocus.restore(in:)`), or its arrows and Delete would go to the list. Tab reaches
the snapshots and the steps separately. In the snapshots ↑ and ↓ select, Space restores, Return renames and Delete
deletes; in the steps ↑ and ↓ go to the step above or below. [Editing](editing.md#history) describes the commands.

## Persisted user state

Everything here is app-wide and outlives a document. Keys and stored raw values are permanent: keep reading
the old ones, and version a key (`.v2`) when its shape changes.

| State | Where it is stored | Owner |
| --- | --- | --- |
| Dock layout | `UserDefaults` `chroma.workspaceLayout.v2` (migrates `.v1`) | `Workspace/WorkspaceLayout.swift` |
| New Document templates, last category and units | `chroma.documentTemplates`, `chroma.newDocument.*`. The first save after a partial or failed read appends the original list to `chroma.documentTemplates.unreadable`. | `Dialogs/DocumentTemplates.swift`, `NewDocumentDialog.swift`, `Panels/PresetStorage.swift` |
| Rulers, grid, guides, units | `chroma.rulerUnit`, `chroma.resolutionUnit`, `chroma.gridSettings`, `chroma.guideAppearance`, `chroma.showRulers`, `chroma.showGrid`, `chroma.showPixelGrid` | `Canvas/CanvasPreferences.swift`, `EditorSession` |
| Properties aspect lock and open sections | `chroma.properties.canvasAspectLocked`, `chroma.properties.open.<section>` | `Canvas/CanvasPreferences.swift` |
| Document window tabs and sizing, appearance, history steps (10 to 500) | `chroma.openDocumentsAsTabs`, `chroma.openDocumentsFillScreen`, `ChromaAppearance` (`system`, `light` or `dark`), `chroma.historyLimit` | `Settings/GeneralPreferences.swift` |
| Photo metadata for Export | `chroma.export.metadata` (`all`, `copyrightAndContact` or `none`) | `Settings/GeneralPreferences.swift` |
| TIFF compression for Export and Export Slices | `chroma.export.tiffCompression` (`none`, `lzw` or `zip`) | `Settings/GeneralPreferences.swift` |
| Color Settings: default profiles (catalog entry or included press IDs), intent, black point compensation, located files (path and bookmark per entry ID) | `chroma.colorSettings.rgbProfile`, `.grayProfile`, `.cmykProfile`, `.intent`, `.blackPointCompensation`, `.locatedProfiles`; frame autosave name `chroma.colorSettingsWindow` | `Session/ColorSettings.swift`, `Dialogs/ColorSettingsWindow.swift` |
| Color panel mode, recent colors (sRGB, newest first) | `chroma.colorPanel.mode`, `chroma.recentColors.v1` | `Panels/ColorPanelPreferences.swift` |
| Snapping | `chroma.snapSettings` | `Canvas/SnapPreferences.swift` |
| Slice marks, Color Sampler marks, and Artboard Outlines | `chroma.showSlices`, `chroma.showColorSamplers`, `chroma.showArtboardOutlines` | `Canvas/CanvasMarkPreferences.swift` |
| Move tool gear menu: hover bounds, group expansion, Layers-panel hover bounds | `chroma.move.showLayerBoundsOnHover`, `chroma.move.expandLayerGroupOnClick`, `chroma.move.showHoverBoundsFromLayers` | `Canvas/MovePreferences.swift` |
| Gradient and pattern presets | `chroma.gradientPresets.v1`, `chroma.patternPresets.v1`, `chroma.patternPresets.selected.v1`. The first save after a partial or failed read keeps the original list under its key with `.unreadable` appended. | `Panels/GradientPresetStore.swift`, `PatternPresetStore.swift`, `PresetStorage.swift` |
| Swatches, their names, groups and open groups | `chroma.swatchPresets.v1`. An entry that can't be read is skipped, and the first save after that adds the original data to `chroma.swatchPresets.v1.unreadable`. Only `AppModel.shared` uses the person's defaults; `AppModel()` keeps its swatches in memory. | `Panels/SwatchStore.swift` |
| Layer-style defaults | `chroma.layerStyleDefaults` | `Panels/EditorSession+Styles.swift` |
| Recent documents, Start window layout | `chroma.recentDocuments`, `chroma.start.*` | `App/RecentDocuments.swift`, `StartView.swift` |
| Projects (Start window) | `Application Support/<bundle id>/Projects.json` | `App/ProjectLibrary.swift` |
| Performance HUD | `chroma.showPerformanceHUD` | `Canvas/PerformanceHUD.swift` |

Projects keep files as bookmarks plus a last known path, so a renamed or moved document still opens and a
missing one can be located again. Add, Move To, drops and Locate keep one reference per standardized path in
each project. If the path is already there, its existing reference moves to the requested folder, including
the original subfolder of a moved tree. Removing anything from a project or from Recent never touches the
file on disk. The store path includes the bundle ID, so the probe and benchmark copies of the app keep their own.
Only the latest outstanding lookup for a file can update its path, bookmark or missing flag. Locate and
opening a file supersede any pending check for that reference.

An absent project store starts an empty library. If decoding fails, Chroma moves the original to a unique
`Projects.unreadable-<UUID>.json` beside it before saving new projects. If reading or moving fails, the
Start window warns that project changes stay in memory for this session and leaves the store untouched.

Guide positions belong to the `Document`, guide appearance is an app preference, and
`EditorSession.showGuides` controls visibility per window.

The app delegate gives `AppModel.shared` the stored `GeneralPreferences` and applies their appearance to the app. An
`AppModel` without a delegate keeps them in memory. `CHROMA_APPEARANCE`, then the launch argument `-ChromaAppearance`,
win over the saved appearance; the Settings control is then disabled and says why.

Tests must not write the real defaults: use `TestDefaults.make(_:)` in `Tests/ChromaTestSupport`.

The ruler unit does not affect pointer coordinates in the Info panel (`Panels/ViewPanels.swift`) or the
status bar (`Workspace/StatusBar.swift`). Both use document pixels. The Ruler's options-bar readout
(`Workspace/OptionsBar+Annotation.swift`) does use it. File ▸ New
(`Dialogs/NewDocumentDialog.swift`) offers a Transparent background even in Bitmap mode.

Saved RGB and managed Grayscale templates carry their working ICC bytes, and CMYK templates their ink ICC,
through [`DocumentTemplate`](../../Sources/ChromaUI/Dialogs/DocumentTemplates.swift). New Document selects the
catalog entry with the same bytes, or lists the template's profile under Other Files.

## Aurora on macOS

Aurora is Chroma's design system. These are its rules.

- **Tokens.** `Theme` (`Theme/Theme.swift`) for SwiftUI and `Theme.NS` for AppKit; the SwiftUI colors are
  defined from the `NS` ones, so there is one source of truth. Chrome uses roles from it: colors, type roles,
  the spacing scale (4, 8, 12, 16, 24, 40, 64), radii and motion durations. No literal colors, type sizes or
  durations in chrome. Neutral grays, one accent, status colors only for problems. Geometry that belongs to a
  feature (a thumbnail's raster size, a brush diameter, a one-device-pixel grid line) stays with the feature.
- **Keyboard focus rests on the canvas.** A document window opens with the canvas as first responder and gets
  it back whenever focus falls to the window (`Canvas/CanvasKeyFocus.swift`), so no panel control shows a
  focus ring until the user Tabs to it or clicks a field. A SwiftUI control made `.focusable()` joins the
  window's key-view loop; nothing else is needed to keep it from taking focus when a window opens.
- **A press outside a text field commits it.** AppKit ends field editing only when another view takes focus,
  and most dock surfaces never do. `CanvasNSView.pressInWindow` sees every press in its window first and
  `TextEditingClicks.endFieldEditing` moves focus back to the canvas when the press lands outside the field
  being edited (a layer rename, a panel or options-bar field), so the field commits as on any focus loss.
- **Controls and accessibility.** Keyboard focus is visible. Text reaches 4.5:1 and icons 3:1 in light and dark.
  A labelled button darkens and shrinks to 97% when pressed (`ChromaButtonStyle`); an icon button shrinks to
  90% (`ChromaIconButtonStyle`); rows and tiles tint and keep their size. Reduced motion keeps the state
  change and drops the scale and travel. A disabled control is flat and says why in its help tag. Controls
  keep their footprint in every state. Everything draggable is also reachable by keyboard or menu.
- **Names for VoiceOver.** AppKit reads a text field through its cell, so the cell has the label. A ⋯ menu's label goes on
  its image, because the menu's own doesn't replace the symbol's. `OptionMenu` always has a label; `showsLabel: false`
  keeps it off the bar. `ChromaSegmented` gives each segment its help or the reason it is disabled (`disabledReason`).
- **For a working tool.** Calm neutral chrome so it does not tint color judgment; the canvas leads; rarely used
  controls live in menus.
- **Canvas chrome** (overlay lines, handles, rulers) sits on arbitrary image content, so it uses a light line
  inside a dark halo instead of theme grays (`Canvas/CanvasStyle.swift`).
- **Icons and panel sizing.** Interface icons are SF Symbols. Dense panels use 28 pt rows and controls
  (`Theme.rowHeight`, `Theme.hitMin`). Extend the hit area with `.contentShape` where neighbours allow.
  Use the system font at macOS sizes (13 pt body).
- **App icon and brand artwork.** Use one recognizable form with depth from material and light.
  The [shipping icon guide](../../Design/AppIcon/final/README.md) identifies the Icon Composer
  document used by the bundler and explains how to export a preview.

Static reading of the code does not prove a screen meets the contrast, focus and keyboard rules. Use the
opt-in snapshot suites to check a changed screen in light and dark, and exercise keyboard focus and actions in
the running app ([Testing and diagnostics](../testing-and-diagnostics.md)).

## Tests that guard this

| Test | Catches |
| --- | --- |
| `Tests/ChromaIntegrationTests/CommitObservationTests.swift`, `ResponsivenessTests.swift` | A commit or pointer move writing an observable it should leave alone |
| `LayersListTests.swift`, `LayersHeaderTests.swift`, `LayersDragHoverTests.swift`, `PropertiesPanelTests.swift` | The AppKit panels drifting from their row models; drag, hover, rename and key behaviour |
| `PropertiesPanelTests.swift`, `ArtboardWorkflowTests.swift` | The Artboard section disagreeing with the options bar, the canvas or undo; a typed move that differs from a drag; a number landing on another board; a locked board moving |
| `ShapePropertiesTests.swift` | A shape's fields disagreeing with its drawn outline, in every kind, mode and depth; lines turning around; a locked shape moving; a linked mask left behind |
| `VectorMaskCommandsTests.swift`, `VectorMaskPanelTests.swift` | Vector mask commands in every menu and button, layer kind and mode: pixels, undo, refusals; the thumbnail's clicks, shape and redraws; narrow rows; Properties; accessible names |
| `GradientFillLayerTests.swift`, `GradientFillDispatchTests.swift`, `GradientFillRowTests.swift` | Gradient Fill layers from the footer and Properties in every mode: pixels, one step per drag, undo, typed numbers, presets, stop colors, locks, refusals; the row's picture and when it is drawn again; the Layer Style dialog's Gradient Overlay |
| `PatternFillLayerTests.swift`, `PatternFillDispatchTests.swift`, `PatternFillWorkflowTests.swift` | Pattern Fill layers from the footer and Properties in every mode: the canvas against the engine's sampler and Fill with Pattern, one step per drag, undo, typed numbers, another pattern, a move still open, masks, the row's picture, files, locks, refusals |
| `PatternOverlayDialogTests.swift` | Pattern Overlay in the Layer Style dialog, opened from the menus, in RGB, Grayscale and Lab: the canvas against the engine's sampler, live drags, OK, Cancel, Preview, an empty library, a deleted or damaged preset, saved defaults, files, refusals |
| `LayerStyleGroupSettingsTests.swift` | Blend Clipped Layers as Group and Blend Interior Effects as Group: live display against a fresh drawing on both backends, OK, Cancel, Preview, files, refusals, names, room in the dialog, Merge Down's reason |
| `DockWorkspaceTests.swift` | Dock layout persistence and migration |
| `DockArrangementTests.swift`, `DockTabDragTests.swift` | A moved tab losing or repeating a panel, group heights, selection or hidden panels; drags, clicks, Escape, menus and accessibility actions on the real tabs; an edit lost with its panel |
| `VectorMaskPathEditingTests.swift` | Each path tool and contour operation on a vector mask against an outline drawn from scratch, through transforms, in every mode and kind of layer; interrupted drags, undo, locks, files; its row, names and buttons as VoiceOver reads them |
| `PathsPanelTests.swift` | The Paths list, footer, menu and dialogs: clicks, rename and Save Path, reorder, keys, gates in every mode, observation cost |
| `SwatchStoreTests.swift`, `SwatchesPanelTests.swift`, `SwatchDragTests.swift` | Swatches lost between launches or to damaged data; `AppModel.swatches` losing names or groups; the panel's clicks, menus, popover and drops; swatch conversion in each mode |
| `HistoryPanelTests.swift` | The History panel's snapshots, footer and context menus: names, rename, delete, disabled reasons, clicks and keys; a click in it keeping the keyboard from the canvas |
| `AdjustmentPreviewTests.swift` | An adjustment's or filter's preview staying on the canvas after its sheet, coming back late, or ending the next dialog's |
| `WindowFocusTests.swift` | A document window's first responder; presses outside the canvas ending inline type editing; the Type controls in Properties while editing; presses outside a layer rename committing it |
| `StartWindowTests.swift`, `StartWindowNewDocumentTests.swift`, `StartAndLayerShortcutTests.swift` | Start navigation, recent file search and order, project organization, template choices and New Document units and modes |
| `NewDocumentDialogTests.swift` | File ▸ New: dragging the canvas, a template picked over a half-typed number, search and selection, swatches, orientation, menu names, the sheet's size |
| `CanvasPickerTests.swift`, `TonePointPickerTests.swift` | Canvas clicks with and without a sheet reaching the tool; a picker outliving what it was started for; picked colors off by more than one code in any depth or mode; history steps; Auto, Reset and their disabled reasons |
| `ColorRangeDialogTests.swift`, `ColorRangePreviewTests.swift` | Color Range's eyedroppers and picture in every mode it allows; messages for clicks with nothing to pick; one history step; the canvas preview out of place, changing the document, or staying after the dialog |
| `CanvasViewAidsTests.swift` | Rulers in every unit, grid geometry, guide preferences |
| `MenuBarTests.swift` | The real menu bar in a child process: enabled items with and without a document, a dialog, a focused text field or the inline type editor, its context menu, titles, shortcuts, what doesn't rebuild it, and Help ▸ Keyboard Shortcuts listing exactly its shortcuts |
| `ControlAccessibilityTests.swift`, `ControlHelpTests.swift` | A rename field, ⋯ menu or options bar control without a name; a segment, dial or tool without help or the reason it is disabled |
| `BrushTipControlsTests.swift` | The brush button and popover changing another tool's brush, a disabled control that doesn't say why, the pointer's outline |
| `GeneralPreferencesTests.swift`, `SettingsPaneTests.swift` | Stored preferences that can't be read or are out of range; appearance precedence; a history limit that misses an open document, loses a redo step or counts as an edit; unlabelled Settings controls; a half-typed number that applies |
| `SettingsWindowTests.swift` | The real scenes in a child process: ⌘, with no document and over a dialog, one instance, Escape and ⌘W, each pane's size; documents opening in tabs or separate windows; Help ▸ Keyboard Shortcuts with every scene's menu items |
| `ShortcutCatalogTests.swift` | Help ▸ Keyboard Shortcuts: each key no menu has, pressed in the view that handles it; names, search, the empty state and what VoiceOver reads |
| `CMYKCommandAvailabilityTests.swift` | Native CMYK selection controls and Quick Export availability |
| `InterfaceColorCanvasTests.swift` | A chip, picker square or hue strip showing a document color differently from the canvas, for every catalog working space; sRGB documents not presented as direct sRGB; an engine fallback that is not reported |
| `ColorPanelTests.swift`, `ColorPanelHostedTests.swift` | Color panel numbers and gradients against the engine in every mode; one slider moving another; inexact inks; conversions compiled during a drag; what joins the recent colors; mode and recents persistence; the smallest dock |
| `InkDialogTests.swift` | The ink picker's sliders, fields and chips against the document's profile, and untouched codes; Posterize on CMYK plates: preview, late results, every way to close, OK, Undo, refusals, in both depths |
| `LabReadoutTests.swift` | Sampler and pointer Lab readouts drifting from the native samples |
| `ColorProfileInterfaceTests.swift` | Every picker row against the engine's checks for every catalog entry at every depth; Assign and Convert in RGB, Grayscale and CMYK through the dispatch; cancelling; Color Settings persistence and located files; untagged files; swatch conversion |
| `PanelSnapshots.swift`, `PathsPanelSnapshots.swift`, `StartSnapshots.swift` (opt-in) | Visual before/after in light and dark |
