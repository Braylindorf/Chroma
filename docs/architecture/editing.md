# Editing

Read this before changing a tool, anything that turns input into pixels, a command that edits the document, undo,
or a dialog's live preview. It does not cover what the pixels are
([Pixels and color](pixels-and-color.md)), how a changed document reaches the screen
([Rendering](rendering.md)), how it reaches disk ([Files](files.md)), or the views around the canvas
([Interface](ui.md)).

## The pieces

| Piece | Where | Role |
| --- | --- | --- |
| `Tool` | `Sources/ChromaTools/Core/Tool.swift` | A canvas tool. Main-actor. Every method has a default, so a tool implements only what it needs. |
| `ToolContext` | same file | What a tool can see and change: the live `document`, `committedDocument`, colors, `options`, the viewport, `commit`, `revert`, `invalidate`. The UI's `EditorSession` implements it; tool tests use small mocks. |
| `ToolID` | `Core/ToolID.swift` | Every tool and its palette `group`. `Group.tools` is a slot's flyout order (the first is its default) and `Group.shortcut` its key; `ToolPalette.clusters` orders the slots. `ToolID.unbuilt` lists tools shown in the palette whose engine isn't written yet: `unavailableReason` refuses them everywhere and the factory makes a `PlaceholderTool`. |
| `ToolFactory` | `Core/ToolFactory.swift`, `Paint/CMYKTools.swift` | `make(_:)` asks each family (`PaintTools`, `SelectionTools`, `VectorTools`, `AnnotationTools`, `PathTools`, `ContentAwareTools`, `ArtboardTools`); `makeCMYK(_:)` returns the native-ink tool, the shared tool, or one that only explains why it is unavailable. |
| `ToolOptions` | `Core/ToolOptions.swift` and each family's `*Options.swift` | Options-bar settings. App-wide, not per document. A CMYK document keeps a separate set in the session. |
| `EditorSession` | `Sources/ChromaUI/Session/EditorSession.swift` | One open document: live and committed documents, `History`, the tool instances, the pending-edit boundary. |
| `CanvasNSView` | `Sources/ChromaUI/Canvas/CanvasNSView.swift` | Turns `NSEvent`s into `ToolEvent`s and routes them. |

Tool families live in `Sources/ChromaTools/Paint`, `Selection` (which also holds Move, Crop, Free Transform,
snapping and resampling), `Vector` (shapes and type), `Annotation` (see [Annotations](#annotations)) and
`Path` (see [Paths](#paths)) and `ContentAware` (see [Content-aware edits](#content-aware-edits)). Tools and the
session both call the operations in `Ops/` (`PixelOps`, `SelectionOps`, `ImageOps`, `PatternOps`).

`EditorSession.tool(for:)` creates one instance per `ToolID` per session and caches it, so a tool's pending
state belongs to one document. The cache is dropped when the document enters or leaves CMYK, because the two
modes use different tool classes.

Expanding or collapsing a group settles released paint, retouch and fill work before the structure revision
changes. Disclosure carries an open layer or path transform and its previews to the new revision only if
the box was current. A layer transform also copies the disclosure change to the snapshot it will commit.
Remove marks waiting for Return stay staged across that change. A held selection gesture still protects
a layer from Delete while an earlier release is queued.
Path and slice edits settle Grow and Similar first so each command has its own undo step. Empty Curves
channels use the same identity points for keyboard editing and rendering until the first edit.
Moving an imported point respects closer neighbors than the usual minimum spacing allows.

### 16-bit RGB and Grayscale rasters

16-bit RGB and Grayscale documents use straight UInt16 rasters and word layer masks,
including raster caches for editable text and shapes. Editing chooses its implementation from the source
or target raster’s format.

- Brush, Pencil and Eraser use `BrushStroke`’s immutable pre-stroke tile, accumulated coverage and
  validated worker publication. `Exact16Paint` composites from straight UInt16 words at Float32.
  Fill and Stroke use the same compositor. The Gray paint destination projects chromatic color
  through its profile before quantizing and passes neutral device codes through. Channels clamp
  to 0…1 and round to the nearest integer code, with ties up. The encoded candidate is compared
  against the current destination, including when it restores a prior preview. Zero coverage
  skips the pixel. Untouched tiles keep their storage and version.
- Eraser, Clear and Apply Layer Mask write only alpha, preserving the straight color even when
  alpha becomes zero. Paint through a transparency lock edits color with the original alpha
  and skips completely transparent pixels.
- `PixelPermutation` moves whole pixels for flips and canvas quarter turns, and `Exact16Geometry` uses the original
  tile grid for crop and integral translation. Nondestructive crop and Canvas Size keep
  off-canvas samples. Canvas Size translates masks without resampling and composites any
  extension fill beneath the existing Background pixels in Float32. The fill agrees with
  a Double reference within one UInt16 code. Pixels outside the extension keep their words.
  Hard-selection Move derives each preview from the original raster. Its destination uses
  replacement, including transparent and empty source pixels. Cancellation and zero travel
  restore the snapshot. Feathered integral Move keeps both pieces’ straight color. For original
  alpha `a` and selection weight `s`, the lift takes `a*s` and the remainder takes
  `(a - a*s)/(1 - a*s)`, with a zero remainder when the lift is fully opaque. Compositing the two
  pieces at the original location recovers the original alpha. Overlaps use both original
  samples and quantize once. Copy, Cut and Layer via Copy or Cut take the selected pixels or the
  entire plane, including off-canvas words. A feathered selection splits alpha in proportion to
  the selection byte, rounding to the nearest word. Both pieces retain straight RGB, including
  under zero alpha. Cut clears all words at fully selected pixels. The clipboard tests check
  every output word against a Double reference with zero codes of tolerance.
- See [Paste, Place and clipboard precision](files.md#paste-place-and-clipboard-precision) for source
  selection and native sample handling.
- [`Eyedropper.mouseDown`](../../Sources/ChromaTools/Paint/Eyedropper.swift) finishes released paint
  before capturing its sample source. Sampling an active UInt16 raster averages straight device
  codes, including hidden color. Sample All Layers composites only the sample square, at every bit depth and in Float32
  where the document is 16- or 32-bit. Composite samples agree with the Double reference within one UInt16 code.
  See [Workers](#workers) for how those samples reach the swatches.
- Profile conversion passes packed straight device codes to PrismColor and carries coverage separately.
  Uniform tiles evaluate one sample, and a combined profile and depth change quantizes once to the
  requested storage. Conversion, separation and proof agree with the scalar ICC evaluator within one
  destination code, with exact alpha at equal depths.
  See the [RGB](pixels-and-color.md#rgb-working-profiles) and [Grayscale](pixels-and-color.md#grayscale-working-profiles)
  profile routes and [Native inks and ICC profiles](pixels-and-color.md#native-inks-and-icc-profiles) for CMYK
  separation and proofing.

- The Gradient tool evaluates its stops directly in Float32 for exact raster and mask targets. It
  derives each preview from the immutable base, composites with Float32 coverage and quantizes
  once. Exact dithering uses one UInt16 code of range. A no-op final gradient restores baseline storage.
- Destructive Invert blends straight color with the inverse at Float32 using the selection
  coverage. Alpha and zero-alpha words are conserved. Gaussian Blur expands packed native
  words to associated Float32 on the GPU, keeps the filter axes and reduction textures in
  Float32, and quantizes once after blending with the pre-edit sample. Each output band or tile samples
  the immutable raster with a halo aligned to the full Gaussian grid. Encoded candidates retain
  hidden color when coverage rounds to zero. Independent Double references cover the gradient, invert,
  Gaussian blur with and without reduction, and feathered Move within one UInt16 code.
- Solarize uses the same packed-word filter path. It maps each visible straight color channel
  to the lesser of its value and its inverse, then weights the edit by the selection. The
  result agrees with a Double reference within one UInt16 code. Alpha and hidden color are conserved.
- Box, Motion and Surface Blur, Sharpen, Unsharp Mask, Add and Reduce Noise, Mosaic, Emboss,
  Find Edges, Clouds, Vignette, High Pass, Minimum, Maximum, Ripple, Wave and Offset use the packed-word Float32
  path with one or more output regions. Motion Blur and Emboss separate integer displacement from fractional interpolation
  for precision across the canvas. Box Blur and Mosaic sum bounded blocks. Clouds can generate
  pixels in empty bands. The tests check a band seam and selection coverage against Double
  references within one UInt16 code. Ripple and Wave use bounded halos and compute their phase in
  document coordinates. Offset gathers shifted or wrapped source rows from the native baseline.
- Radial Blur, Twirl, Pinch and Spherize gather bilinear taps directly from immutable native
  tiles, with source coordinates evaluated in Double and clamped to the full filter domain.
  Color Halftone also evaluates its rotated grid in Double, in document coordinates. Output
  tiles are independent, so scratch does not grow with the distance between a pixel and its
  source. The references check the results within one UInt16 code.
- Median selects the middle native sample by associated Rec.601 luma, with row-major order
  breaking exact ties. Oil Paint compares the exact integer variance numerators of the four
  associated luma quadrants, taking the first in top-left, top-right, bottom-left, bottom-right
  order on a tie. It averages associated color in Double before selection blending and
  encoding. Both retain the same sampling grids as the other formats. The references check
  the selected colors and the final blend within one UInt16 code.
- Destructive adjustments read packed native words in bands and blend the straight-color result
  by the selection in Float32. Modern Brightness/Contrast, Levels, Curves and Exposure use a
  Float32 lookup table evaluated in Double at each input code. Posterize and Threshold choose bins
  in integer code space. Grayscale writes one Rec.601 device code to all color words, matching the
  compositor's neutral output. Alpha and hidden color are conserved. The tests compare each adjustment
  with a Double reference within one UInt16 code. Destructive filter and adjustment availability
  follows the selected target. See [Filters and destructive adjustments](rendering.md#filters-and-destructive-adjustments)
  for mask staging.
- Exposure raises encoded values to the profile's `WorkingColorProfile.toneGamma`, applies gain and offset, and
  returns through the gamma correction and that same power. `toneGamma` is one power through the middle of the
  profile's curve: 2.2 for sRGB, Display P3 and Adobe RGB, 1.8 for ProPhoto RGB, 1 for linear spaces, the curve's
  own value for dot gain, and 2.2 for lookup-table profiles. [`Adjustment.resolved(for:)`](../../Sources/ChromaCore/Adjustments/Adjustment.swift)
  supplies it when a filter runs and when `RenderLayer.plan` or `CPUComposite` reads the layers, so assigning a
  profile changes the composite. It is never saved with the adjustment.
- New adjustment and fill layers in an exact document have UInt16 masks. The
  compositor applies their colors, opacity and masks in Float32 for exact output. The layer
  creation commands and property edits share the normal history and preview paths. The composite
  agrees with the Double reference within one UInt16 code.
- Flatten Image composites exact rasters and word masks in Float32 through group isolation, clipping,
  layer styles and adjustment layers. It mattes the resulting image onto white and encodes straight
  words once. The stacked Double reference checks every channel within one UInt16 code.
- Merge Down and Merge Visible share the Float32 composite. They retain the destination’s native
  tile grid where it is exact, keep its RGB where merged coverage is zero and retain unchanged
  tile storage. The merge tests check the resulting straight words within one code of a Double reference.
- Copy Merged weights composite alpha by the selection in Float32 before the one conversion to
  straight words. It writes a marked 16-bit PNG and preserves the source tiles. Its Double reference
  covers straight color and alpha within one code.
- Magic Wand, Quick Selection, Color Range, Grow and Similar compare the maximum per-channel
  difference of straight native words. One tolerance unit on the 0…255 scale is 257 codes.
  Color under alpha 0 is ignored at 8 and 16 bits: every fully transparent pixel matches as zero.
  Sample All Layers reads the Float32 composite encoded to words once. Color Range converts
  interface swatches to Gray device codes for matching. Magnetic Lasso averages
  associated Rec.601 luma from those words before its Float32 Sobel pass. Selection Brush derives
  coverage from geometry and retains the ordinary byte selection mask. If a composite sample is empty or
  has the wrong dimensions, sampling fails and keeps the existing selection.
- Paint Bucket and Magic Eraser compare associated integer color and alpha, normalized by
  `65535²` for the existing tolerance and fringe. Background Eraser compares straight Float32
  values decoded directly from visible native words, using its existing percentage tolerance.
  The bucket blends from the pre-gesture raster in Float32. The erasers reduce alpha and keep
  all RGB words. Their write candidates agree with a Double reference within one code.
- Object Selection and Select Subject use the bounded 8-bit sRGB analysis image for Vision in
  every storage format. Differences below the analysis image’s resolution may be lost. These tools
  produce byte selection coverage and leave the source raster and its native words intact.
- Red Eye reads an immutable native raster and corrects the connected pupil inside its bounded
  area with Float32 strength and byte selection coverage. Pointer drags change the search box.
  The worker writes once on completion and keeps alpha and hidden color. Its result agrees with
  the Double reference within one UInt16 code.
- Dodge, Burn and Sponge accumulate Float32 dab coverage across revisits. Each result is
  recomputed from the immutable raster or word-mask baseline, so a preview is never an input
  to a later dab. Exact raster Dodge and Burn reuse the Float32 tonal result before coverage
  for up to eight tiles under the current dab. The brush worker keeps at most 32 active coverage
  tiles and spills evicted tiles to an anonymous temporary file. A scratch failure cancels the stroke and restores
  any published preview. The final codes agree with a Double reference within one code.
- Color Replacement matches visible straight native RGB against the pre-stroke sample. It
  uses the same bounded coverage field and computes its hue, saturation, color or luminosity
  blend with Float32 from the raw baseline. Its Double reference checks the color and alpha
  within one UInt16 code.
- Clone Stamp reads the committed native raster or a bounded eight-tile Float32 cache of
  the pre-stroke composite and gathers bounded donor windows once per dab. The worker accumulates
  coverage in the same bounded field and recomputes each preview from the immutable raw destination
  words. The Double reference checks both sampling modes within one UInt16 code.
- Blur and Sharpen brush dabs take their 3×3 neighborhood from the pre-stroke native raster
  or the bounded Float32 composite cache. The worker gathers the dab and its halo into a
  bounded Float32 window. Larger dabs read their taps directly. Coverage accumulates from
  the same baseline across revisits. The Double references check the final color and alpha
  within one UInt16 code.
- Healing Brush and Spot Healing keep the donor, boundary correction and accumulated dab
  mixture in associated Float32. They take donor colors from the pre-stroke native raster
  or the bounded composite cache. Healing Brush gathers a bounded donor window for the
  per-pixel writeback. The coverage store spills the mixture along with each
  tile's coverage. The references check the final blend within one UInt16 code.
- Smudge and Mixer Brush reconstruct the live associated Float32 sample from the original
  words and the accumulated dab mixture. Smudge snapshots its pickup before writing a dab,
  staging large pickups in a separate eight-tile cache and spill file. Mixer Brush samples
  the same live state into its Float32 reservoirs before writeback. Sample All Layers reads
  the immutable composite through the bounded cache. A terminal pass restores original
  tile versions and storage when the final encoded words match their baseline. The stroke
  references keep unquantized state through every revisit and check the final words within one code.
- Content-Aware Fill, Remove, Patch and Content-Aware Move sample associated Float32 from
  native tiles and write only the weighted edit. A move keeps the repaired backdrop in Float32
  through overlap with the drop. Mask writeback expands storage in document coordinates
  using the outside default and retains the original mask if the encoded values match.
  Writeback retains hidden RGB when coverage rounds to zero and projects
  edited Gray pixels through the working profile before encoding. The deterministic references
  check word-mask and raster outputs within one UInt16 code.
- `ImageOps.maximumSide` limits each document side to 300,000 pixels. Rotate Canvas, Crop and Perspective Crop
  check the output dimensions before mapping pixels. Image ▸ Crop checks the selection bounds after
  pending edits finish and reports a refusal without changing the view or undo history.
  Image Size, Canvas Size and New Document also use
  `DocumentSizeLimit` to ensure one flat copy fits in memory. Image Size and Canvas Size may keep or
  shrink a side already over the limit. The dialogs disable OK with the reason, and the session and
  `AppModel.createDocument` check again.
- Image Size maps exact raster planes and word masks with the inverse pixel-center mapping in
  `ImageResampler`. Nearest neighbor carries the selected straight sample and weights its alpha
  by the footprint coverage. Bilinear and clamped Catmull–Rom bicubic filter associated Float32
  color and encode once. Bicubic downsampling integrates a box footprint. Filtered pixels whose
  alpha rounds to zero are clear. Pixels near a transformed edge use a 4 × 4 coverage estimate.
  Masks filter coverage directly as words and mix in their outside default at the edges. The
  Double reference checks RGB, alpha and mask words within one code. Unchanged dimensions retain
  the original tiles and mask revision.
- Arbitrary canvas rotation and Straighten Layer use the same sampler for raster planes and word
  masks. Quarter turns with integer grid alignment permute words. The
  arbitrary rotation test checks bilinear color, alpha and mask results within one UInt16 code.
  A sized, rotated Crop combines rotation, crop offset and output scale in one inverse sample. Flips and
  quarter turns move a mask of any size. Resampling writes at most 67,108,864 word samples or 1 GiB of byte samples
  (`ImageOps.canMapMask`). A geometry edit that needs a larger mask stops before publication, so a stale mask cannot
  remain over moved pixels. Straighten Layer retains the ruler and Redo on refusal. A dense selection
  may grow to 1 GiB, including intermediate crops. Larger existing selections can shrink or turn in place.
  Trim can reduce an oversized import even when the result exceeds the size allowed in the crop dialog.
  Without effects or independently clipped layers shaped by masks alone, Trim samples the CPU composite inward from each edge without flattening the canvas.
  It compares Float32 values for exact rasters and word masks and rounds to Float16 for other RGB rasters.
  Deep groups use a serial scan on a dedicated stack. For effects or clips that can extend beyond the base, the session passes
  `Compositor.trimBounds` to `ImageOps.trim`. It reads the rendered composite in bounded regions at
  sampling precision, expanding occupied tiles and cached shape outlines by the effect reach up through
  the groups. A mask with coverage outside its bounds calls for a full scan. When only
  masks shape an effect or an independent clip, even an empty tile can have coverage. The crop
  keeps off-canvas pixels and masks in this case because they can still cast a visible shadow.
- Artboard creation, adoption and movement keep exact raster tiles and move masks by their origin.
  Slice and Slice Select edit only the slice rectangles. Both paths retain every stored pixel and
  mask word through undo and redo.

- Perspective Crop rectifies exact pixels and word masks with the inverse homography. Integer-grid
  crops copy native samples. The trapezoid test checks bilinear color, alpha and mask words within
  one code of a Double reference.
- An affine edit that cannot render its new shape or text cache leaves the original layer intact.
  A pixel-aligned flip of an imported UInt16 cache previews the same stored pixels that the commit permutes.
- Free Transform and the Move transform controls sample from the immutable raster. A feathered
  selection lifts and resamples associated color in Float32, then composites over the original
  sample's retained coverage before encoding. Whole-layer transforms also resample linked masks.
  Cancellation and identity restore the baseline, and an intervening command resolves the pending
  transform before reading its input. For a fractional bilinear translation, the word mask's
  interior shares the same tap weights across pixels and its edges use footprint coverage.
  The integration tests check fractional translation and
  selection scaling within one UInt16 code of a bilinear Double reference.
- Core Text and shape tools draw exact vector caches into bounded associated Float32 bands.
  `Exact16VectorRasterizer` encodes directly into destination tiles and compares candidates
  against the committed raster. Affine transforms and Image Size redraw editable geometry in
  native storage. Whole-pixel moves, flips and quarter turns move the cached words directly.
  Transforms resample an imported plane, or text whose font is unavailable,
  from its cache to preserve the appearance. Projective Free Transform reprojects editable shape
  outlines and draws their caches in the document’s native storage.
  Rasterizing a type or shape layer retains its native cache. Tests check authored color and
  coverage within one UInt16 code and verify that returning a live edit to its baseline reuses
  the original tiles.
- Define Pattern captures native straight words and applies selection coverage to alpha.
  `Pattern` stores an optional little-endian `rgba16` field alongside the required `rgba8` field in
  the existing preset JSON. Older stores read the byte copy, which also supplies thumbnails
  and legacy painting. Fill with Pattern and Pattern Stamp sample the words for exact targets
  and accumulate coverage against the native baseline in Float32.
- Fill Path draws coverage into Float32 bands before weighting it by the byte selection. It paints
  through the area paint pipeline into exact pixels or a word mask. Stroke Path accumulates
  disconnected Brush, Pencil and Eraser contours against one native baseline. Other supported
  stroke tools restart their brush state and sample the settled staged document at each contour.
  The completed path is one history step.
- Layer Style editing keeps raster words intact. On an exact raster, Rasterize bakes the styled
  source over transparency, including the mask and opacity, while retaining the layer blend and
  clipping flags for the surrounding stack. The bake retains hidden RGB and unchanged tiles.
  The isolated bake evaluates effect blends against the layer and transparency. A live effect
  that blended with the surrounding stack can look different after baking.
  A linked Pattern Overlay moves with the layer and follows its affine transforms. Perspective and Warp leave the pattern as it is. Image Size scales its period
  and origin with the canvas, including when the overlay is unlinked.
The [flat export contract](files.md#16-bit-flat-files) covers direct rows,
recomposition and scaling.
Layer masks created on exact rasters or in an exact document use UInt16 coverage. Brush, Pencil and
Eraser accumulate coverage against the original mask and quantize once per candidate. Apply Layer
Mask multiplies the original alpha by coverage and rounds once to the nearest code. Disable and
undo retain every stored word. Crop, flips and quarter turns move mask words without resampling.
Selections stay 8-bit. Making a mask from a selection expands each byte by 257. Loading
a mask as a selection rounds its effective coverage to bytes. Selection weights for mask
painting are multiples of 1/255. CMYK masks use the same brush engine as RGB masks,
including blend mode, flow, pressure, tilt, smoothing and airbrush. The mask Eraser lays
down the background swatch.

Applying a layer mask or changing its Density or Feather requires unlocked pixels and
transparency at every depth (`LayerLocks.preventsCoverageChange`). A position lock alone
allows these edits.

Density and Feather apply to coverage during compositing, selection loading and mask
application. Apply Layer Mask prepares adjusted coverage once per operation tile and
reads the stored plane directly at the default settings. Painting, inverting and
filtering edit the stored samples. While painting a
mask with live settings, the brush publishes changed tiles over the stored plane and settles
those tiles into the plane at commit. Scaling a mask scales its single feather radius by the
square root of the local area scale. Translating or cropping without resampling
retains its radius.

## From an event to a history step

1. **Input.** `CanvasNSView.mouseDown` makes the canvas first responder, lets Space-drag panning and guide
   drags take the event first, then turns off mouse coalescing so every pointer sample arrives, and pins the
   effective tool as the drag tool: that tool receives the rest of the gesture even if modifiers change.
   `toolEvent(_:stripOption:)` converts the event to document coordinates with pressure, tilt, modifiers, click count and
   timestamp. Tilt points the way the pen leans on the page, so it turns with the view. For CMYK tools other than
   Hand, Zoom and Rotate View, the view also captures a `CanvasGestureInput` at pointer-down (layer, paint target,
   mask identity, options, selection, ink, profile) and attaches it to every event of the gesture, so later samples
   act on what the user pointed at even if the document changes underneath.
2. **Keys.** `CanvasNSView.handleKey` leaves ⌘ and ⌃ combinations to the menus, except ⌘Space, which zooms. Space is the temporary Hand.
   Return, Escape, Delete and the arrows go to the active tool when the canvas has focus. A tool with pending
   state sees character keys before the tool shortcuts do. The canvas is a document window's resting first
   responder (`CanvasKeyFocus`): it takes focus when the window opens and whenever focus falls to the window,
   so these keys work without a click first.
3. **The tool edits the live document.** A tool assigns to or mutates `ctx.document` during the gesture and
   calls `ctx.invalidate(rect)` with the changed document rectangle so the canvas redraws that area. Overlay
   feedback (handles, outlines, labels) is returned from `overlay(_:)` as `OverlayItem`s and refreshed with
   `ctx.invalidateOverlay()`; it never touches pixels.
4. **Commit.** When the action is complete the tool calls `ctx.commit("Action Name")` exactly once. A tool that laid
   down a paint color passes the one it captured at the press (`commit(_:painting:)`), which puts it in the recent colors.
   `EditorSession.commit` validates a CMYK document's ink stack (and reverts with a message if it is invalid),
   constrains edits to what the color mode allows, records a `History` entry, makes the live document the
   committed one, and bumps `structureRevision` and `pixelRevision`.
5. **Cancel.** Escape reaches the tool's `keyDown` or `cancelPending`. While a drag samples through the Eyedropper that
   ⌥ puts in place of a paint tool, the Eyedropper takes it first, in every color mode. `ctx.revert()` restores the whole
   committed document, so a tool calls it only for its own live edit, never from a late callback after
   something else may have committed.
6. **Inline type editing.** `InlineTextEditorController` re-renders the uncommitted layer as the person types, and
   ends in one of two ways:
   - **Commit:** ⌘Return, keypad Enter or a press outside the text, as one history step. Return adds a line. On the
     canvas the Type tool commits on the press. Elsewhere in the window, the canvas's mouse-down monitor commits before
     the press reaches its view (`CanvasNSView.pressInWindow`, `TextEditingClicks`), so a press in the dock, the tool
     palette or the status bar acts on the committed document.
   - **Cancel:** Escape puts the layer back as it is in `committedDocument`, so a command committed meanwhile
     stays, and removes a layer that was never committed, without a history step. During an input-method composition
     Escape ends the composition only.

   **Settings changed while editing** belong to the edit: they show at once and commit or cancel with the typing.
   Presses in a region marked `keepsTextEditing()` keep the editor open, and a control there that takes the keyboard
   when clicked gives it back on mouse-up. The regions are the options bar, whose Type settings and the foreground color
   arrive through `typeStyleChanged`, and the Type section of Properties, which shows `EditedTypeStyle` and writes
   through `EditorSession.restyleEditedText` and `restyleEditedCharacter`. Return in one of its number fields goes back
   to the text. The options bar passes on only settings that change, so Undo and Redo in the editor put the bar's back
   with the text.

   **Character settings go to the selection**, from either place: font, size, color, tracking, baseline shift, caps,
   horizontal and vertical scale, underline and strikethrough (the options bar has the first three). The selection is
   widened to whole characters, and with every letter selected the layer's own settings change. At a caret they style
   what is typed next (`caretStyle`) until the caret moves away. Typing over letters takes the style of the first one.
   Paragraph settings are always the layer's:
   alignment, line spacing, the space before and after paragraphs, and the size of a paragraph's box. A position lock
   refuses a new box size. While a box handle is dragged the canvas shows the size, and Properties gets it at the end.
   A click in the text can move the selection before the control it leaves has finished, so a control that stays open
   must not write its last value then: the number fields write only as a number is typed, and the color picker passes
   the `EditedTypeTarget` it opened with. Copy and paste carry plain text.

   **Undo inside the editor** has its own steps, which never touch the document's history. `recordStep` runs before
   each change to the text or the caret's style and keeps the words, settings, box and selection. Typing joins one
   step, as do a box drag, a panel control's gesture and a run of changes to one options-bar setting. Undoing past the
   first step does nothing. A change to the layer from outside the editor drops the steps, so undo can't take that change back.

   The Layers panel lists the edited layer from the start of editing, so committing it never moves the rows.
   `TypeTool.overlay` draws the resizable frame for paragraph text. Point text uses the inline caret and
   selection alone. The inline view includes point-text caret positions beyond the visible glyphs.

## Snapping

`ToolContext.makeSnapper` collects real targets at the start of a gesture. The grid adds one arithmetic
candidate per moving edge, center, or handle on each axis. Canvas drawing and the session use the same
grid intervals and subdivision cutoff, with the horizontal interval scaled by the view's pixel aspect
ratio when measuring screen distance. The closest target within six view points wins on each axis, with
real targets winning a tie. Gridlines contribute no smart-guide marks. Hidden guides and gridlines are
excluded, including when Extras is off. View ▸ Snap To ▸ Grid is an app-wide preference and stays available
while the grid is hidden.

## Pending state and the command boundary

A tool can hold three kinds of unfinished work:

| Kind | Examples | How it ends |
| --- | --- | --- |
| A live edit in `document` that is not committed | A stroke in progress, a move drag | `commit`, or `revert` |
| Pending geometry, parameters or a snapshot | Free Transform, the Crop frame, a polygonal lasso, a lifted selection, inline text editing | `commitPending` / `cancelPending` |
| Work still running on a worker after mouse-up | A large brush stroke, shape or edited shape outline (`supportsDeferredBrushCommit`), a rectangular or elliptical marquee, a closed freehand or polygonal lasso | `resolvePendingPaint` |
| An applied Free Transform whose pixels are being made | Free Transform after Return | `resolvePendingPaint` or `resolvePendingBeforeCommand` finishes it, unless the command deletes one of its layers. Escape cancels it. |
| Released selection or crop being applied | Selection Brush, single-pixel marquees, closed Magnetic Lasso, Crop and Perspective Crop after Return | `resolvePendingBeforeCommand` finishes it before a command. History cancels pending work. |
| Foreground analysis still running after mouse-up or menu invocation | Object Selection, Select Subject | `resolvePendingBeforeCommand` cancels without waiting |

A tool reports unfinished work through `hasPendingState`, including a released stroke awaiting commit.
Commands and readers that require a settled document use the pending-edit boundary.

- **Commands** (menus, panels, dialogs) call `EditorSession.perform(_:_:)`. It ends any dialog preview, calls
  `endPendingToolEdits()`, applies the edit and commits. `endPendingToolEdits` asks every cached tool to
  `resolvePendingPaint(_, includeInProgress: true)` and then calls `resolvePendingBeforeCommand(removing:_:)`
  on tools still pending. By default this commits. For deletion, the boundary includes every descendant of
  the removed layers in `removing` so tools such as Move and Content-Aware Move can discard targeted edits.
  Crop keeps a released frame across ordinary layer commands and discards an unreleased Straighten line.
  `CropTool.dropStaleFrame` resets it when the canvas size changes.
- **Undo, redo, history jumps and snapshot commands** call `cancelPendingToolEditsForHistory()`. This drains
  released paint first, so Undo can revert the finished stroke. Mixer Brush cancels any stroke the worker has yet to publish.
  The boundary then cancels remaining pending state. If it cancelled the
  active tool, Undo stops there. The others continue with what was asked.
- **Changes without a history step** (selecting a layer, expanding a group) use `modifyWithoutHistory`,
  `changeLayerFocus` or `setGroupDisclosure`. They update the committed document too, so a later `revert` does
  not undo them.
- **Layers header edits** to Opacity or Fill preview on the layer where they began. The command and history
  boundaries call `LayersHeaderController.finishEdit()` before changing layers or taking another snapshot, so
  an interrupted field or slider edit keeps its own undo step.
- **Readers** that need a consistent document (save, export, close and quit in `DocumentActions` and
  `ChromaAppDelegate`) call `endPendingToolEdits()` or `afterPendingToolEdits { … }` before taking their copy.
  The boundary runs synchronously, so a command immediately after mouse-up can wait for the RGB or native-ink
  worker to drain.
  Save captures the history entry and pixel aspect and orders writes by session and
  destination. See [Files](files.md#save-ordering-identity-and-quit).
- **Switching tools** ends pending edits in the other open sessions, then calls the old tool's `deactivate`.
  The default implementation commits pending state.
- **Work that only a later click completes** but is already a step, such as a shape with one anchor, goes when
  `endPendingToolEdits()` calls `Tool.discardUnfinishedLayer`.

Rules that follow:

- A tool that keeps a snapshot must never write it back after a command has run. Record
  `ctx.structureRevision` with the snapshot and treat a different value as stale.
- `Tool.overlay` can run inside a SwiftUI update, so it must not change observed state. A tool says
  that its pending state is stale with `Tool.hasStaleState`, and the canvas then leaves out its box, preview, guides and
  labels and shows the vector mask outline that a move hides. Move and the path tools drop a stale box after the update,
  which refreshes `isFreeTransforming`.
- A new command goes through `perform` or one of the no-history helpers. A session operation that must
  commit by hand (as several in `Panels/EditorSession+*.swift` do) calls `endPendingToolEdits()` first.
- Finish pending edits before reading the selection for a command. Reselect reads the remembered
  mask after subtraction finishes. A canvas size change, including a history jump, discards
  remembered masks with incompatible dimensions. Modify Selection settles pending edits before
  computing the new mask. In CMYK, Delete, Fill and adjustments finish pending selections before
  choosing the affected pixels. A marquee or freehand lasso can commit its shape before mouse-up.
  Pressed while a selection is being made or selected pixels are being dragged (`SelectionTools.isWorkingOnSelection`),
  Delete is about pixels in every color mode and leaves the layer in place even if finishing leaves no selection.
  Delete finishes a selection that another tool is still making before it chooses between pixels and layers. With no
  selection, a transform or move that Move holds is dropped with its layer, as in the Layers panel. With a selection that
  the layer can't lose pixels to, Delete says why and leaves what Move holds open.
  Both Layers panel actions pass `.revealSelectionOrAll` to `addMask`, which reveals
  the whole layer if no selection remains. Reveal Selection and Hide Selection require
  a selection after pending edits finish. Free Transform calls `SelectionTools.finishMatches` before
  checking the layer target so a mode change can keep the current transform box open.
- A new kind of pending work joins the existing boundary: implement `resolvePendingPaint` or
  `resolvePendingBeforeCommand`. Both RGB and native inks use this boundary to preserve input order.

Merge Down, Merge Visible, Flatten Image and Apply Layer Mask settle pending tool edits and set one
history entry per successful command. Merge and Flatten use throwing compositors at every depth.
A failed render leaves the layers, history and Redo intact.

Flatten Image refuses a lone, unmodified Background only when its pixels cover the canvas opaquely.
`EditorSession` remembers the opaque result of a white or paper matte by raster revision, offset and
canvas size. For an unknown raster the menu checks up to 4,096 pixels of native alpha. On larger
canvases it skips the opacity check so menu validation never scans a large image. The path that
holds both the full composite and the white matte checks that the two buffers fit in physical
memory before rendering. Banded rendering does not need those buffers.

Merge Visible counts and merges visible top-level layers. A hidden clipping base keeps its whole
run out of the merge, even if the clipped layers have their eyes on. If merging a visible group
would discard such a run inside it, the command asks for the base to be shown first.

Merge Down uses the same clipping rules in each color mode. It
composites two Normal, non-adjustment clips over transparency and keeps the result clipped to
their shared base. If either clip is an adjustment or uses another blend mode, Merge Down bakes
the visible clipping run with its base. It does the same when the base
[separates its clipped layers](rendering.md#blending-groups). With such a base in the merge, it refuses if anything
but empty and hidden layers lies below. When it crosses between clipping runs, it bakes the
visible layers of both runs against their original bases. Hidden siblings stay in the stack.
When grouped clips merge into a pixel base with effects or a blend mode, only their colors are
baked. The base keeps its mode, Fill, opacity, masks and effects to blend with the layers below.
When the effects themselves must be baked, Merge Down refuses if an effect can blend with layers
outside the merge. Effects drawn from a cached shape outline can supply a backdrop even when the
layer has no painted tiles. Merge Visible can include the backdrop in the same composite.
Native CMYK edits the plates directly in either depth. See the
[native CMYK command rules](pixels-and-color.md#adding-a-native-ink-operation).

`assignRGBProfile` and `convertRGBProfile` live in
[`EditorSession+RGBProfile.swift`](../../Sources/ChromaUI/Session/EditorSession+RGBProfile.swift).
`assignGrayProfile`, `convertGrayProfile`, `convertGrayMode` and `cancelGrayProfileConversion` live in
[`EditorSession+GrayProfile.swift`](../../Sources/ChromaUI/Session/EditorSession+GrayProfile.swift).
RGB and Gray assignment use `performImmediately` when `Document.exact16BitEditingUnavailableReason`
is set and use the conversion worker otherwise. Native CMYK assignment (`assignInkProfile`) uses `perform`.

[`runDocumentConversion`](../../Sources/ChromaUI/Session/EditorSession+Inks.swift) runs profile conversions and managed
mode changes on a cancellable worker. It commits inline text, settles pending tools and ends any dialog preview
before taking the document snapshot. At completion it settles pending tools again and accepts the result only
if the worker is uncancelled, `documentRevision` matches and no preview is active. The session publishes
in-place results through `performImmediately` as one history step. A flattened CMYK conversion opens a separate
document through `AppModel.adopt`.

Paste and file placement share the worker through `runImageTransfer`. A drop publishes all its layers in
one step. `cancelPendingToolEditsForHistory` cancels pending transfers and consumes Undo while a transfer is pending.

`EditorSession.runningEdit` names the edit on a worker, including the CMYK clipboard commands and a plain mode change,
and holds the task that ends once its result is published or refused. Set it for any new work of this kind: Close and
Quit [wait for it](files.md#save-ordering-identity-and-quit). `stopRunningEdit` lets go of it at once, and the task then
drops whatever the worker returns. Closing a session does the same, so nothing is published into a closed document.

## Annotations

Color samplers and user slices are document data (`Document.colorSamplers`, `Document.slices`, in
[`Annotations.swift`](../../Sources/ChromaCore/Model/Annotations.swift)), so they follow every rule above: each add,
move, resize, rename or delete is one history step, and Color Sampler, Slice and Slice Select report a drag in
progress as pending state, editing `document` live and committing on mouse-up (a command mid-drag commits it
first; Undo cancels it). The canvas draws them whatever tool is active (`CanvasOverlayView.Content.slices` and
`.samplers`). Samplers sit on pixel centers, at most `ColorSampler.limit`, numbered by their order; slices
stack in array order (the last on top for hit-testing) and are numbered by position (`Slice.numbers`).
Geometry operations in `ImageOps` carry both through `Document.mapAnnotations` alongside the guides; a sampler
that leaves the canvas is removed and a slice is clipped to it.

The Ruler's line is session state held by the `RulerTool` instance: never a history step or pending state, and
not saved. Views read it through `RulerTool.readout`, written when a gesture ends and at most 30 times a second
during one. Slice Select's selected slice is likewise tool state (`SliceSelectTool.selection`). The options-bar
commands behind them (Clear All, Straighten Layer, slice name and bounds) are in
[`EditorSession+Annotations.swift`](../../Sources/ChromaUI/Session/EditorSession+Annotations.swift); Straighten
Layer rotates the active layer with `ImageOps.rotateLayer` and is gated where transforms are.
See [Sampler and Info readouts](ui.md#sampler-and-info-readouts) for how `ColorSamplerReadings` refreshes the Info panel’s sampler values.

## Artboards

`ArtboardTool` in the Move slot draws a new board outside existing boards and adopts overlapping selected
top-level layers in their stacking order. A drag inside a board moves its whole subtree, including editable
vector geometry and mask origins. The Move tool also moves a selected board as a unit. Drag a handle to
change the clip rectangle while keeping the contents in place. Shift constrains new rectangles to squares and
moves to one axis. Each gesture commits once on release. Escape, Undo, tool switches and other commands
discard drags in progress. Boards use the finite document canvas, and position locks prevent moving or resizing.

`EditorSession+Artboards.swift` handles the presets, dimensions, orientation and background that the options bar and
Properties set, the options bar's add command and the exact position Properties sets. `moveArtboard` uses the tool's own
`ArtboardTools.translate` and limits (`positions`), so a typed move and a drag to the same place leave the same
document. A position lock refuses both a move and a new size, and no lock applies to the background. New content goes inside the active board via `Document.insertNewContent`. Layers can be moved in and
out of a board, and a board stays at the root of the layer tree. The tool and command gates require RGB-backed
storage. Converting the layer tree to native CMYK requires flattening the boards first.

Whole-image affine operations in `ImageOps` carry board rectangles with the canvas, using the enclosing
axis-aligned bounds for a rotation. Perspective Crop similarly encloses the surviving warped rectangle.
Cropping the canvas clips its visible output without exposing content outside the board.

## Move tool targeting

With Auto-Select on, a Move click picks its target through
[`MoveTargeting`](../../Sources/ChromaTools/Selection/MoveTargeting.swift): the topmost visible layer with pixels
under the pointer (one pixel and one mask code read per layer, top down), or in Group mode the outermost group
that holds it. Artboards are not groups for this purpose: Group picks the outermost group inside the board, and a
layer in no group is picked itself. There is no auto-select while a pixel selection is active or when the click
is inside the active artboard. Selecting is not a history step. With Expand Layer Group on Click
(`MoveTargetingContext.expandsGroupsOnAutoSelect`, from `MovePreferences`), the same focus change expands the
groups holding the target, before the gesture records its revision, so the click can still drag.

The canvas hover outline ([Interface](ui.md#layer-bounds-on-hover)) calls the same `autoSelectTarget`, so it
always shows what a click would select. With [Transparency Shapes Layer](rendering.md#blending-groups) off,
a clip blended independently can be picked anywhere its base's masks reveal it, including beyond the base's paint.
Native CMYK targets use plate alpha, including paper at full coverage.
Hidden ink under zero alpha does not count as a hit or extend snap bounds.

The selected rows decide what a drag or a nudge moves, whichever of them is active. A pixel selection is lifted
only from a single pixel layer. Any other row, and several rows together, move as whole layers and the selection stays
where it is, as in the Free Transform box. `TransformLayers` checks them by the same rules (`TransformTarget.move`):
a hidden row, or a pixel or position lock on a layer that would move, refuses the whole move. Layers with no place on
the canvas, such as an adjustment without a linked mask, don't count. Two things differ. A board moves as a unit,
whatever locks the layers in it have. Without a pixel selection, position-locked layers stay behind, hidden or not,
while the others move, and pixel locks don't count. Hidden layers go along with their group, but nothing moves unless
something on show does.

Move drags and arrow-key nudges finish pending color matches before reading the selection.
They share integral placement across modes. An integer translation copies only
the visible rows within the shifted selection bounds. Other transforms resample coverage.
In native CMYK, whole-layer moves
change raster offsets and linked mask placement while retaining the same plate storage. A selected-ink
drag previews the shifted selection bounds and cuts and composites native samples once on commit,
using the original selection weights. Free Transform, its box and its numeric fields are unavailable
for native CMYK plates.

## Text character styles

`TextContent` holds base character settings and optional UTF-16 runs. Range edits preserve unrelated
attributes. Replacement inherits the character style before the insertion, or the first character's
style at the start. Whole-layer character commands clear the corresponding override from every run.
Baseline shift, caps and the letter scales have no stored base value, so setting one for the whole layer makes a run over
all the text. `characterStyle(in:)` leaves a mixed attribute nil, which the controls in `CharacterControls.swift` show as
mixed.
Image resizing scales run sizes, baseline shifts and paragraph spacing with the base font; affine transforms apply to the
laid-out glyphs. Profile and mode edits convert base and run colors together.

### Type to a path or a shape

`TypeConversion` runs Type ▸ Create Work Path and Type ▸ Convert to Shape on the one selected text layer, each as one
history step, from its `TextOutline` (see [Rendering](rendering.md)). Create Work Path replaces the Work Path and makes
it active. It changes no layer, so locks don't matter, and repeating it with the same letters records nothing. Convert to
Shape replaces the layer's content with a curved shape and keeps the antialiasing setting and everything else about the layer.

`TypeConversion.unavailableReason` answers for the menu (through `MenuFacts`), the session and the engine. Both commands
refuse text with no visible letters, a font that isn't installed, a character without an outline and more anchors than a
`CubicOutline` holds. Convert to Shape also refuses a pixel lock, letters of different colors, since a shape has one
fill, and native CMYK. The session keeps the answer about the letters until the text changes. Text being edited is
committed first. The menu doesn't follow each key, so until then it leaves the letters out of its answer.

## Workers

Tools and contexts are main-actor. The following workers have different input and delivery rules. Do not copy
one worker's rules onto another kind of work.

| Worker | Where | Delivery |
| --- | --- | --- |
| Brush rasterization | `Paint/BrushRasterWorker.swift`, `BrushWorker.swift`, `CMYKBrushStroke.swift` | One serial `.userInteractive` queue. **Every input sample is processed, in order.** Only finished display updates are merged before the main actor applies them. Published tiles are copy-on-write snapshots. Mask updates carry the worker’s paint-damage history along with its coverage so the compositor can redraw the dab and its effect halo. `drain()` waits for work submitted by that worker. |
| Area operations (gradient drag, wide fills, Magic Eraser, Red Eye and content-aware edits) | `Paint/AreaPaintWorker.swift` | One request at a time. Gradient keeps only the newest waiting request. Content-aware fills submit released actions in order. |
| Eyedropper with Sample All Layers | `Paint/Eyedropper.swift` | The sampler from `ToolContext.compositeColorSampler` composites with a `Compositor` of its own. Each swatch keeps its newest waiting point, and a released sample is final. The colors belong to the app and ⌥ can end the Eyedropper without a tool change, so `EditorSession.finishColorSamples` waits for the samples of every open document at a canvas press, before a command, before X or D, and when `activeDialog` presents a dialog. A dialog reads the colors before the command it runs. Call it before other code uses or stores the colors, as the `+` buttons in the Swatches and Gradients panels do. A sample is dropped if anything has written to its swatch since it was asked for (`swatchRevision`), and Escape drops the samples of a press in progress. Sampling one layer finishes inside the event. |
| Shape preview | `Vector/ShapePreviewRenderer.swift` | Coalesced: only the newest waiting request is rendered. A finished result shows even when a newer request has overtaken it, so the pixels follow a pointer that never rests. On release, `ShapeTool` waits only for the exact final geometry. With deferred commits and ink bounds over 65,536 square pixels, the event returns while an outstanding preview finishes. A command, history change or new press drains the worker first. Smaller shapes and contexts without deferred commits finish synchronously. If the tool rejected a preview and no result remains, it renders the missing pixels synchronously only if the layer still holds the requested shape. |
| Vector mask preview | `Path/VectorMaskOutline.swift` | The same queue (`PreviewWorker`), building the dragged mask. |
| Path perspective preview | `Path/PathTransform.swift` | The same queue, fitting the outline that the overlay draws. |
| Selection masks | `Selection/SelectionWork.swift` | A serial worker builds large selection masks. Magic Wand, Grow, Similar and Quick Selection read their colors and match them there on canvases over 512 × 512 pixels, and inside the event on smaller ones. A command, a tool switch or a press with another tool finishes waiting work first. Quick Selection queues strokes in order. Each takes its colors at the press, starts from the preceding selection and commits a step if it changes the selection. Escape drops only the newest Magic Wand click or Quick Selection stroke, so earlier edits finish even when the worker is busy. History commands cancel a stroke under the pointer and finish earlier strokes. Undo drops a single waiting match. With several released strokes or Magic Wand clicks waiting, Undo finishes them and takes back the last step. Redo and history jumps finish released work first. Results publish only while the live document, active layer and base selection still match. |
| Edge tracing | `Selection/MagneticTrace.swift` | The Magnetic Lasso and Freeform Pen share `MagneticTraceGesture`. Its worker takes the newest waiting pointer sample and caches a bounded composite gradient window. The gesture discards traces from an obsolete anchor or document state. |
| Crop and Perspective Crop | `Selection/CropJob.swift` | One serial queue processes large crops on immutable document snapshots. Each tool validates the document checkpoint before publishing the whole crop as one step. |
| Free Transform | `Selection/TransformContent.swift` | `TransformJob` makes the pixels of a transform applied with Return on the serial transform queue, one layer at a time. The tool publishes the result as one step if the document is still the one it began from. |
| Foreground analysis | `Selection/ObjectSelectionTool.swift`, `ForegroundMask.swift` | Object Selection and Select ▸ Subject share a cancellable Vision worker and status-bar progress. The analysis image is bounded to 1024 px on the longest side. The returned mask maps back to the drawn rectangle or lasso, or the full canvas for Subject. |

In automatic mode, `BrushTool.shouldUseWorker` sends deferred ink to the worker at any size. With deferred
commit support, it also sends mask strokes, Spot Healing and destinations of at least a megapixel. Otherwise
an RGBA16F mask stays synchronous. The remaining diameter checks use ≥ 200 px for masks or selections,
≥ 120 px for Smudge, Blur, Sharpen, Spot Healing or Clone Stamp and > 200 px for ordinary tips.

The freehand curve waits for the next distinct point to shape its last segment. After 18 ms
without a new point, the ordinary RGB Brush can show that segment as if released. One task
tracks the pause per burst. A copy of the path, touched coverage and raster goes through the
same brush and layer stack, on the stroke's usual queue. This draft exists only for canvas
invalidation. The next paint update also redraws the previous draft region, and cancelling or
finishing clears any remaining draft. History, sampling and the next real dab see only the
ordered stroke. Airbrush, masks, constrained lines, tips over 256 px and segments exceeding
the distance, spacing or pixel work limits skip the draft. Each published paint batch carries
the timestamp of its latest productive input, and the draft carries the held drag's timestamp.

RGB, mask and native-ink strokes share `BrushRasterWorker`. The RGB brush reserves parallel tile edits for
the finish drain to protect frame delivery. A synchronous drain of a bounded exact stroke accumulates
dirty regions and publishes the changed tiles with the terminal update. Exact pixel dabs that fit
the resident coverage and pickup windows can finish in parallel across tiles. Spill-backed pickup
stays serial. `CMYKBrushStroke` can process
independent tiles within a dab during the drag while preserving sample order. A CMYK plate brush
uses Normal mode and deposits on pointer samples. Eraser removes coverage, or applies the background ink
with coverage held fixed when transparency is locked. The stroke captures the background recipe at
pointer-down, including a pending area sample.

[`CMYKBucket`](../../Sources/ChromaTools/Paint/CMYKBucket.swift) uses the RGB bucket's connected
scanline traversal and anti-alias feather. Wide fills run on the area worker with a byte of
coverage per pixel and a bounded cache of merged scanline bands. Selection coverage multiplies the
fill weight. Transparency lock holds ink coverage fixed. A mask target matches the mask's stored
gray values and uses the same foreground swatch, blend mode and grayscale mapping as mask brush
strokes. Sample All Layers applies only to plates in CMYK.

[`CMYKEyedropper`](../../Sources/ChromaTools/Paint/CMYKEyedropper.swift) finishes released paint
before sampling. A paint gesture can capture an unpublished ink sample and resolve it on its
worker. With a mask target, the sampler averages native mask coverage into the corresponding
interface swatch. The pressed sampler shows the sample-size outline. Escape restores each
swatch changed during the drag and discards that drag's queued samples. `EditorSession.finishColorSamples` leaves ink
samples alone, because a canvas press, X and the color picker take a pending one along as a `PaintInk`. D replaces both
inks. Fill and Canvas Size finish pending samples when OK applies them. Code that reads the foreground ink itself, as
the Swatches panel's `+` button does, calls `finishForegroundInkSample` first, which waits for no later background sample.

### Brush tips

`PaintOptions.tip(for:)` gives the settings and shape a tool paints with. `BrushTool` and `CMYKBrush` both read it, so
a setting a tip can't use is settled in one place, and `tipShapeUnavailableReason(for:)` says why its control is
disabled. `BrushPath` places the dabs and `BrushTipCache` turns each one into a kernel. Both native storage layouts
use both, and so does `BrushPreview`, which draws the options bar's pictures. Shift-click joins the
last completed Brush, Pencil or Eraser stroke to the click. Holding Shift during a drag locks
the dominant axis of the first shifted movement until Shift is released. CMYK forwards each queued
stroke's painted endpoint to the next stroke, including when a no-op falls between them.

`BrushTipPose` applies the pen's tilt to a dab. Pen tilt sets angle turns the tip to point where the pen leans. From
upright to a quarter of full lean it eases there from the set angle, because an upright pen's direction is noise. Pen
tilt sets roundness takes the set roundness down to a tenth of itself at full lean. Both move in whole degrees and
percents, so dabs under a steady pen share a kernel within the cache's fixed budget. A mouse, an upright pen and a
brush with both switches off paint the set tip. `Tool.brushOutlineShape` gives the canvas that same pose for the
pointer's outline.

Nothing saves `BrushSettings`: tool options start from their defaults in each run.

The Healing Brush, Pattern Stamp, Color Replacement and Background Eraser use the brush worker at any
diameter. These strokes and the Magic Eraser and Red Eye area tools publish only while the captured document,
paint target and selection match. A command discards unfinished work without draining the queue.
`ToolContext.retouchCompositeSource` supplies a worker-side composite snapshot for precise merged sampling
in Healing Brush and Magic Eraser. Red Eye and Color Replacement require a color document and a pixel
target. Native CMYK has its own paint dispatch.

In 8-bit and half-float documents, a Sample All Layers stroke or fill reads the visible image through
[`PaintComposite`](../../Sources/ChromaTools/Paint/PaintComposite.swift), which composites a 512-pixel block when the
tool first reads it. `ToolContext.paintCompositeRegions` supplies the renderer for a snapshot of the document. A stroke
costs what it touches, whatever the size of the canvas. Every request waits for the GPU, so a fill that has reached
several blocks composites the missing blocks in the same 1024-pixel square together.

Paint Bucket reads the active raster directly and stores coverage in tiles as the flood reaches them.
[`PaintTileReader`](../../Sources/ChromaTools/Paint/ColorMatch.swift) keeps the last source tile, because a lookup for each pixel dominates a large fill.
Edge tiles use only the remaining width and height of the fill area, even for single-pixel strips.
Float32 All Layers uses a bounded composite tile cache. A failed composite discards the fill and reports
the error on the main actor, including when a worker prepared the edit.

| Tool | Paint behavior |
| --- | --- |
| Mixer Brush | `MixerBrushInk` uses Smudge’s live-pickup pipeline at every diameter. It carries a foreground or Option-click load and blends it with pickup from the active target or the visible composite. Wet controls pickup, Load controls available pigment, Mix controls the pickup proportion, and Flow controls deposit per dab. Digit shortcuts adjust Flow. Load and Clean apply after every completed stroke, including strokes that leave the pixels unchanged. Commands finish released strokes and abandon strokes still under the pointer. |
| Healing Brush | Option-click captures a source point. `HealingBrushInk` translates the donor and shares `SpotHealing.blend` for boundary correction in Normal mode. Replace copies the donor directly. All Layers samples the visible donor and backdrop. Aligned retains the source offset. |
| Red Eye | `RedEye.correct` searches a bounded click or drag region for a connected red pupil and darkens and desaturates it without affecting neutral catchlights. |
| Pattern Stamp | Samples the selected Patterns panel preset. Aligned anchors it to the canvas origin. With Aligned off, the stroke start sets its origin. |
| Color Replacement | `SampledBrushInk` matches pre-stroke color under the brush and uses a component blend while retaining alpha. |
| Background Eraser | Uses the same sampling and matching as Color Replacement. It removes alpha from pixels or paints black into a mask. Protect Foreground excludes colors similar to the foreground swatch. |
| Magic Eraser | `MagicEraser.erase` matches the clicked color in the active layer or merged image. It removes alpha or darkens the mask by opacity and selection coverage. Contiguous uses `ConnectedPaintRegion`, shared with Paint Bucket. |

Both eraser variants require unlocked transparency to erase pixels. Bounds, visibility, pixel locks, selections
and mask revisions use `PaintDestination` for these paint tools. During a stroke the tool checks
the layer at its original index path, including the visibility of each parent. If the path no longer
leads to the original layer ID, the tool looks up the layer by ID in the current document.

### 32-bit RGB paint and sampling

Clone Stamp, Blur, Sharpen, Smudge and Healing read associated Float32 from the native raster
or a bounded, pre-stroke composite tile cache. Smudge snapshots the live donor window before each
dab. Spot Healing applies its boundary correction to Float32 donor samples, with alpha restricted
to coverage. Sharpen retains signed straight color, and Color Replacement retains extended RGB in
its component blend. Dodge and Burn multiply the signed channels by exposure and use tone-range
weights at black and white for luminance beyond those endpoints. Sponge scales chroma around the
unchanged luminance.

Define Pattern stores an optional associated Float32 plane alongside the preview bytes. Pattern
Stamp uses this plane in Float32 RGB. Paint Bucket compares associated Float32 color and alpha
before filling. Eyedropper averages associated samples before returning a straight Float32 swatch.
Gradient evaluates Float32 stops directly on CPU and Metal. Selection and mask coverage use their
native coverage planes.

Free Transform opens one box around the selected layers' content. `TransformLayers` walks selected
groups in stack order, including nested groups and the children of artboards, and includes each layer
once. Artboard frames stay in place. Pixel, text and shape content carry their linked masks. Groups,
adjustments and solid fills contribute only theirs, and a fill stays a fill of the whole canvas. Hidden
layers inside a selected group come along without widening the box. A single pixel layer can lift a
marquee selection, while a layer set moves whole layers. A locked or position-locked member blocks the
edit, as does a selected layer that is hidden. Perspective and Distort require each type layer in the
set to be converted to a shape or rasterized. Shapes with an initial fill boundary require rasterizing.

[`TransformBox`](../../Sources/ChromaTools/Selection/TransformBox.swift) is the box itself: corners, handles, drags,
snapping, numbers and the reference point. `FreeTransform` moves layers with it and `PathTransform`
[a path](#transforming-a-path). `TransformHost` is the tool that has one open, Move or a path tool, and the options bar
and Edit ▸ Transform reach it through `SelectionTools`.

`FreeTransform` sends one display-only sample for the set with `ctx.setTransformPreview(_:)`.
`EditorSession.isFreeTransforming` drives the Move options bar's Free Transform checkbox. Turning it
off applies the transform as Return does. Mode, the box's numbers and Interpolation appear while the box is open.
Edit ▸ Transform opens that same box in Scale, Rotate, Skew, Distort, Perspective or [Warp](#warp) mode. Switching
modes keeps the current quad and bend and ends the current drag. Modifier chords still override the handle
behavior. A context without a preview renderer can still display the handles and commit the edit.
A linked pixel mask previews its density and feather with the same scaled radius as the commit.
A lifted selection leaves the layer masks in their original positions.
`TransformCommit` reads the original rasters and masks and publishes one document and history step.
It processes a layer set serially on a worker so one member's scratch is live at a time. Projective
shape previews use the captured raster, just as pixel previews do. At commit, `ShapeProjection` applies
the existing shape transform before the projective map. It fits cubic segments with at most 0.02 px of
pointwise error and retains the contour operations and fill rules. A control on or across the horizon
or an outline beyond the supported limits refuses the entire edit. A command
that resolves the gesture waits for this result before it takes its own snapshot.

Return, or turning the checkbox off, applies a transform that makes many pixels on a worker (`TransformJob`), and the
canvas takes input meanwhile. `FreeTransform.inlinePixels` is the most pixels, read and written, that are made inside
the event. A bent box always goes to the worker. A whole layer whose stored samples only change places counts for
nothing at any size. That goes for exact turns made from the menu or with numbers, for exact flips made with numbers,
and for moves by whole pixels of 16-bit text and shapes and of pixel layers that keep their stored format. Other text
and shapes are drawn again wherever they go. A lifted selection is composited with the pixels that stayed, so a large
one always goes to the worker. While the worker runs, the box is closed and the preview stays without its handles
(`TransformPreview.hidingHandles`). The preview goes and the layers and history step arrive in one main-actor turn, so
no frame shows neither. A command, Undo, Redo, a save, another tool, a new drag, a nudge and a group's disclosure
finish the transform first. Again is available meanwhile and repeats the transform that is landing. Escape cancels it
and leaves the layers as they were before the box opened. Deleting one of its layers discards it. So does any change
to the document that doesn't pass the pending-edit boundary, so the result never replaces a newer document. Cancelling
stops the worker between layers and between blocks of a layer's pixels. Text, shapes, masks and lifted selections are
finished once begun.

The box is also numbers ([`TransformNumbers`](../../Sources/ChromaTools/Selection/TransformNumbers.swift)): the
document position of its reference point in pixels, width and height in percent of the original, and an angle, a
horizontal and a vertical skew in degrees. The sides are scaled, then skewed, then turned clockwise. Corners hold one
number less than that, so `TransformBox` keeps the numbers while the box is open: turning it keeps the skews, and any
other drag keeps the angle. `set(_:to:in:)` changes one number about the reference point through the same `present` as a
drag. A distorted box shows the numbers of the parallelogram through the middles of its edges, and an edit scales, turns
or skews all four corners alike, so its distortion stays. An entry equal to the rounded number on show changes nothing.
A side under 0.1%, a skew of 90° or more and a size the engine can't hold are refused with a message. Width and height
are linked by default, as a corner handle keeps proportions (`SelectionOptions.linksTransformSize`), and a negative one
flips only its own side. A quarter turn entered for a box that has only been turned about its middle is
`LayerTurn`, and any other flip or quarter turn that lands on whole pixels also moves samples as they are.

The reference point (`TransformReference`) starts in the middle and keeps its place on the box. Rotation, Option-scaling
and the numbers use it. The nine squares in the options bar put it on a corner, an edge or the middle. On the canvas, a
press on the cross takes it, except in the middle or on a handle, where the press moves the box or works the handle and
Option takes the point. It settles on those nine places unless Control is down. Moving it changes no pixel and adds no
step. `TransformPreview.referencePoint` carries it to `encodeTransformHandles`, so it is drawn in the frame of its box.

`TransformReadout` is what the fields observe. It is written when an edit or a drag ends and at most 30 times a second
during one. Its `box` changes with each opened box, and an entry names the box it is for. `ScrubField.onTyping` reports a
number that is still being typed, and the tool takes it in before the box is dragged, turned or applied, so it never
reaches another box or goes in twice. Return in a field enters the number and leaves the box open, and Escape there only
puts the old number back.

Canvas-centered flips and exact turns use the same layer set. A 90° or 180° turn rotates the open quad or applies one
undoable turn about the set's current bounds. `LayerTurn` anchors mixed-parity bounds on the same integer center.
`PixelPermutation` reindexes native RGBA and CMYK samples, selected coverage and linked masks. It turns the tile grid
along with the pixels, so each tile of a whole layer comes from one other tile. Every core copies tiles, or bands of a
mask: whole rows where rows stay rows, and small blocks that stay in the cache for a quarter turn. Tiles that share
their pixels are copied once and still share them. A turn of a hard selection goes in blocks too: those that are fully
selected are copied whole, and only blocks at the selection's edge, or where translucent pixels land on others, are
worked out pixel by pixel. Flip Horizontal and Flip Vertical move stored pixels the same way,
color under zero alpha included, as a size of −100% in a box does. Only pixels that the flip has to convert to the
document's format are sampled. Hard marquee selections lift their selected samples and advance the selection, leaving
the linked mask in place. The floating samples composite over uncovered pixels in RGBA8, RGBA16F and RGBA32F. Hard
selections replace native word and ink samples in RGBA16U and CMYK. Feathered RGB, Gray and Lab selections use the
floating selection's coverage. Native CMYK supports discrete turns with whole-layer or hard selection targets. Text and
shapes retain their editable geometry.

Again (⇧⌘T) applies the session's last committed transform to the current layer set around its shared
bounds. `TransformRepeat` keeps affine scale and rotation and the document-pixel center offset, or
normalizes a projective quad to the source bounds. Discrete turns and flips repeat around the new
bounds. The session holds no saved transform state. While a box is open, on layers or on a path, Again applies it and
repeats that transform. If applying it comes to nothing, so does Again. If the box was around selected pixels and
applying it leaves none selected on the canvas, Again keeps that step and says why it repeats nothing, because a repeat
would take the whole layer. An untouched box closes and the last committed transform is repeated, as after Return.
Again leaves the box open when it can tell beforehand that the transform doesn't work on the layers or path, and when
the box refuses a number that is still in its field (`OpenTransform`). A repeat that fails only while it is applied,
because the result would be too large or a warp would lose a hidden layer, finds the box already closed: an untouched
one is gone and a changed one keeps its step. The menu item stays available while a box is open, because a number still
in its field may be all that changes it.
[`ImageResampler`](../../Sources/ChromaTools/Selection/ImageResampler.swift) resamples rasters and masks in
tile-aligned output blocks. It projects occupied source tiles to find candidate blocks and uses the
inverse mapping to bound each block's source window, including the filter's taps and area footprint.
Small jobs fit in one block with the same sampler. The planner subdivides a block when its window
exceeds the staging limit. Each Metal job rebases the mapping to its output and source origins in
Double before using Float32 on the GPU. The Double sampler resolves ambiguous boundary coverage
and nearest-neighbor positions. The CPU samples in parallel when Metal is unavailable, the
coordinates require more precision, or the window cannot be staged. Cancellation is checked
between blocks.

Float32 rasters use premultiplied `rgba32Float` textures and convert to the destination format at
writeback. `LiftedPixels` also keeps Float32 precision when it splits and composites a selection.
For affine bilinear and bicubic transforms, `MetalExact16Resampler` reads straight UInt16 texels.
The CPU splits each coordinate into integer and fractional contributions in Double. The GPU marks
boundary and numerically sensitive samples for the Double sampler, which reads the same staged window.
Word masks retain their native precision and composite partial coverage over the mask default.
Exact rasters keep their tile grid. Equal output words keep the original storage and version.

### Warp

Warp bends what the box holds, before the box scales, turns or tilts it. `WarpPatch` is a bicubic Bézier patch of sixteen
points in widths and heights of the box, and [`WarpSurface`](../../Sources/ChromaCore/Warp/WarpSurface.swift) is that
patch taken through the box's own mapping. So the other modes, their numbers and turns work on a bent box as on any other,
and its frame stays the one it had at rest. A grid that reaches the horizon of a perspective is refused.

In Warp mode `FreeTransform` draws the grid instead of the box. The four corners and the eight points beside them are
handles, and a corner takes the points beside it along. A press inside takes the surface at that place, which stays under
the pointer while the points change as little as that needs (`WarpPatch.moveSurface`). Handles snap as the box's do.
[`WarpStyle`](../../Sources/ChromaTools/Selection/WarpStyle.swift) makes a patch from a bend, a horizontal and a vertical
distortion. At zero that is the patch at rest to the last bit, which leaves the ordinary transforms to run. Another preset
keeps the numbers, Custom keeps the grid as it is, None puts it back, and dragging the grid makes it Custom.

A bend can turn the surface over or lay it across itself. `WarpMesh` divides it into triangles that stray from it by at most
a 32nd of a pixel, up to 256 cells along a side. A point belongs to one triangle of each sheet, so folds have no holes, and
later rows and columns lie over earlier ones. `WarpSurface.solve` then finds the exact place from the triangle's. A pixel
that an edge or a fold goes through is the average of sixteen samples, except with Nearest Neighbor. Any other pixel takes
one sample with the chosen interpolation, as in the other transforms.

[`WarpResampler`](../../Sources/ChromaTools/Selection/WarpResampler.swift) writes 16 tiles at a time from Float32 samples,
and a block that would read more than half a million source pixels is split. RGBA16U layers keep their tile grid and
extent. Linked masks and the coverage of selected pixels go through the same surface, a mask up to a 32nd of the box past
its edge. Shapes and linked vector masks keep their outlines, which `WarpSurface.bend(_:)` fits with cubics to within 0.02
pixels. A mask's feather grows by the surface's area scale at the middle of the mask.

`TransformTarget.warp` refuses type, linked pattern fills and shapes with an initial fill boundary. Opening the grid also
refuses anything the grid would silently cut off (`TransformLayers.warpRefusal`): hidden layers of a group outside the box,
vector masks that reach past it, and masks that do so on fills, adjustments and groups with one. The bend is one “Warp”
step. `TransformRepeat` keeps it for Again, which makes a preset anew for the size of the next box. Paths refuse Warp.

## Edit commands

Clear and the canvas Delete key with a selection require unlocked pixel and transparency coverage on pixel
targets at every depth, including native CMYK. Cut and Layer via Cut use the same locks on the source
raster. On native CMYK layers, Copy and Layer via Copy read the active visible raster. Layer via Copy
and Layer via Cut insert above it at the original placement. The source layer’s mask, opacity and fill
affect Copy Merged, while the active-layer commands use the raw plates and the pixel selection.
Position locks permit these edits because the source raster does not move. The native clipboard does
not target layer masks. See [Paste, Place and clipboard precision](files.md#paste-place-and-clipboard-precision).

At zero opacity, Fill and Stroke record no paint or history step. This keeps the saved state and Redo
intact. Solid Fill, including native CMYK Fill, and Stroke settle pending tool edits first.

With a layer mask selected, Fill, Fill with Pattern and Stroke convert paint colors to coverage using
the brush's luma calculation. The edits respect pixel locks, visibility, selection or stroke coverage,
opacity and blend mode. The Preserve Transparency control applies to pixels. Clear and the canvas Delete
key with a selection paint black into the mask, weighted by the selection. With no selection, the canvas
Delete key deletes selected layers. An offset mask expands using its outside default. Each changed mask
records one history step and keeps its stored depth. Unchanged coverage keeps its storage and adds no
history step.

Pattern fills write into destination tiles, with repeats anchored at the canvas origin. `ScaledPattern`
interpolates associated color across the wrap when enlarging and uses a periodic integral of the source
pattern to average each pixel's footprint when reducing. At 100% `PatternOps` and `MaskPixelOps` read
the original samples directly.

## Content-aware edits

`ContentAwareTool` uses `AreaPaintWorker` and publishes a single native-format layer edit after mouse-up.
The status bar shows the running action. Escape cancels pending work, including Fill while another tool is
active. Commands and tool switches finish released fills, with a wait of up to four seconds. Deleting the
target discards its fill. Undo and redo cancel work still running and publish work already finished. A result
must match the live document, active layer, paint target and selection revisions.

| Tool or command | Behavior |
| --- | --- |
| Remove | `RemoveTool` marks a hole with a red brush overlay. Starting with Shift constrains the stroke to a straight line. With Remove After Each Stroke off, Return or Apply fills the marked strokes together. An existing selection restricts both the stroke and its donors. |
| Patch | `ContentAwareDragTool` drags an existing selection or a provisional lasso. Source fills the selected area from where it is dropped. Destination fills the drop from the source. Normal translates and harmonically blends the donor. Content-Aware searches near the donor with Structure and Color controls. Transparent retains the target beneath transparent donor pixels. |
| Content-Aware Move | The same drag places selected texture and updates the selection. Move synthesizes the vacated area, while Extend keeps the original. Transform On Drop holds an affine box until Return applies or Escape cancels. Drag inside to move, use any of eight handles to scale or flip, or drag the rotation handle or outside the box to rotate. Option scales about the center. Shift constrains corner proportions or snaps rotation to 15° steps. The worker resamples associated color and selection coverage together, with area filtering for shrinking axes and whole samples for pixel-aligned turns, flips and translations. |
| Edit ▸ Fill ▸ Content-Aware | Fills the current selection on the pixel or mask paint target, sampling outside the selection. For pixel targets, Sample All Layers starts off and can be enabled to use the visible composite. Mode blends the reconstructed color with the active target at writeback. Opacity scales the selection's coverage. |

RGB, Gray, Lab and Bitmap use the regular projection and history path. Native CMYK is gated. Remove, Patch and
Fill can edit standalone layer masks. Move requires position and transparency to be unlocked. Sample All Layers
uses regional Float32 composite readback where the document uses Float32, and writes only to the active layer.

`ContentAwareEdit` limits the edit to a 2.25-megapixel bounding box with a 4096 px longest side, and limits the
donor window to four megapixels. `PatchMatch` searches coarse to fine, excluding the hole and transparent or
disallowed pixels from donor patches. A fixed seed drives random search. Neighbor
propagation and patch voting refine the field on Metal for larger grids and through a matching CPU reference
for smaller grids. Reconstruction samples native donor texels and `ContentAwareBlend` matches boundary color.
The worker writes changed tiles in their storage format.

## Selection tools

Sparse documents can exceed the space available for a canvas-sized mask, including after a rotation.
Before sampling pixels or scheduling work, commands and tools check `ImageOps.newMaskReason` for
each new selection or full-canvas layer mask, including the masks on adjustment and fill layers.
The limit is 1 GiB per mask. A selection uses one byte per pixel and a word mask uses two.
Refusing the operation leaves the document and its history intact.

Rectangular and Elliptical Marquee, Lasso and Polygonal Lasso use `SelectionEditQueue` for released shapes.
They build, combine and compare masks on the selection worker when the canvas exceeds 512 × 512 pixels or
Feather exceeds 16 pixels. A click that deselects follows any waiting masks. Each gesture combines with the
preceding result, which also determines whether Shift and Option shape the marquee or combine selections.
Escape drops the live gesture or, if there is none, the newest waiting edit. History and group disclosure
finish released shapes first. Commands and tool switches also commit geometry still under the pointer.

| Tool or command | What it does |
| --- | --- |
| Single Row and Column Marquee | `StripMarqueeTool` selects a one-pixel strip across the canvas at the pointer's final position. It uses the marquee selection modifiers and Feather control. |
| Selection Brush | `SelectionBrushTool` builds a soft coverage mask from the stroke at the chosen Size and Hardness. Its mode is its own setting, `selectionBrushMode`, which starts at Add. The selection modifiers are read at pointer-down as in the other tools, except that Option alone adds when the setting is Subtract. New and Intersect keep only pixels under the stroke, which counts once at its strongest coverage. The canvas tints the recent stroke until the result is ready, in the subtracting color for Subtract and the adding color for the other modes. |
| Magnetic Lasso | `MagneticLassoTool` traces display-composite edges while the pointer moves. Width sets the search radius, Contrast sets minimum edge strength, and Frequency controls automatic fastening. Click adds a point, Delete removes it, and Option-click or Option-drag switches to straight segments or freehand. Click the starting point, double-click or press Return to close. Escape cancels. The selection uses the chosen mode, feather and anti-alias settings. |
| Object Selection | `ObjectSelectionTool` finds foreground instances in a rectangle or lasso, on the active layer or in the visible composite when Sample All Layers is enabled. The selection mode combines the result with the original selection. |
| Select ▸ Subject | `EditorSession.selectSubject` finds foreground instances anywhere in the visible composite and replaces the current selection in one undo step. If analysis finds no foreground within the requested region, both entry points keep the prior selection. |
| Select ▸ Color Range | Selects the canvas by color, from the Foreground color, a custom one, or any number sampled from the image. `ColorRangeImage.selection` ([`ColorRange.swift`](../../Sources/ChromaTools/Ops/ColorRange.swift)) gives a pixel full coverage at a color and none just past Fuzziness, by the largest channel difference. With `a` the best match among the added colors and `r` among the removed ones, coverage is `a(1 − r) / (1 − ar)`: added colors stay selected, removed ones are left out, and colors between them fade toward the nearer one. Invert then swaps the result. `ColorRangeSamples` keeps at most 32 colors, and colors too close to tell apart at that Fuzziness count as one. The image is the visible composite, as words in an exact 16-bit document and as bytes in every other. OK replaces the selection in one history step. |
| Select ▸ Select and Mask (⌥⌘R) | Also opened from the selection tools' options bars. Radius uses `SelectionEdge` to solve coverage inside a band around the selection, using the composite for Selection and the active layer's image for layer outputs. A local color line between foreground and background samples estimates coverage. Smart Radius narrows the band near hard edges. `SelectionOps.refine` then applies Smooth, Feather, Shift Edge and Contrast. The Refine Edge brush paints where that band is ([below](#the-refine-edge-brush)). Show Edge displays the band, and View Opacity controls the overlay or backdrop. Decontaminate Colors replaces partial-edge color with locally sampled foreground color in the new layer's native storage. New Layer with Layer Mask supports native CMYK color replacement. The plain New Layer output is unavailable in native CMYK. `EditorSession.applySelectAndMaskInBackground` prepares the output on a cancellable worker and installs it in one history step if the document revision still matches. Every output except Selection deselects, and the new-layer outputs hide the source layer. Each mask output installs the refined mask on its target and promotes it to word coverage for exact 16-bit RGB-backed storage. |

### The Refine Edge brush

`SelectionEdgeStrokes` holds the brush strokes of Select and Mask as geometry: points, diameter and whether the stroke
erases. `SelectionOps.refine` draws them into each tile at the mask's own scale, so a preview made from
`strokes.scaled(by:)` and the full-size result share one outline to within a pixel of the coarser one. Later strokes win.
An added area joins the band at any Radius and ignores Smart Radius. An erased area leaves the band and keeps its
selection. It adds no new source of foreground or background colors, so erasing changes nothing beside it. Without a
stroke that adds and without Radius there is no band and the picture isn't read.

A painted area can be far from the selection. Anchors within the tile's halo are exact, and beyond it
`DistantAnchors` finds them on a canvas grid of at most 1024 cells a side with colors from the `overview` reader, so
memory per tile doesn't grow with the painted area. Decontaminate Colors widens its search with the widest added stroke.

`SelectAndMaskPreviewModel` keeps the strokes, their own undo and redo, and the brush size while the dialog is open. The
preview is two pictures, both worked out off the main thread:

- `SelectAndMaskSource.overviewPicture` refines the whole document at no more than `CompositeSampler.previewSide` pixels.
- `SelectAndMaskDetail` reads the visible area at a power-of-two reduction that suits the zoom, once the view settles,
  and refines only that with `SelectionOps.refine(_:_:strokes:in:guide:overview:)`. It keeps the pictures it read, so a
  new stroke or setting repeats only the solve. At full size its mask has the output's own bytes.

`SelectAndMaskCanvas` shows them as layers in document coordinates. During a stroke it only extends a tinted shape layer
and moves the outline. The refinement starts after pointer-up, and the tint goes when a picture that includes the stroke
arrives. `handleKey` takes the bracket keys, Space, ⌘Z, ⇧⌘Z and the zoom keys, except while a text field has the
keyboard.

### Align and distribute layers

The alignment menu and Straighten Layer check each child at most once per search for content or a lock.
Using a lazy compact map followed by a first-element lookup can repeat the search at every ancestor.

`LayerAlignment` measures raster bounds from native alpha, shape bounds from the painted geometry and text
bounds from the transformed frame. Group bounds are the union of the children with positioned content.
Selected artboards use their frame. Layer effects and masks do not extend these bounds. A selected ancestor
and its descendants count as one item. A group with a position lock anywhere in its subtree stays fixed.

Align To Selection uses the pixel selection bounds when present and otherwise uses the selected content.
Align To Canvas uses a common enclosing artboard or the document bounds. Alignment needs one layer for an
explicit rectangle and two for a layer union. Distribution needs three layers with Selection and two
with Canvas. With an explicit rectangle, the outer content bounds go to its edges. Distribution spaces
the chosen anchors, and Distribute Spacing equalizes the gaps using each layer's extent. Position-locked
layers count toward the bounds and keep their position. Native CMYK uses the same placement rules.

`EditorSession.alignLayers` measures and applies integral offsets inside `perform`, after pending tools
resolve. It uses `VectorGeometry.translate` for layers and linked masks and `ArtboardTools.translate`
for whole boards. The pixel selection stays in place. The command records one history step when content moves.

## Paths

`VectorPath.swift` stores cubic subpaths in document coordinates. An anchor's incoming and outgoing handles are
absolute points. `Document.activePathID` picks the visible Work Path or saved path. `Document.activePath` is that
path or, when its row in Paths is chosen, the active layer's [vector mask](#vector-masks-and-the-path-tools).
`Document.mapAnnotations` maps anchors and handles through the same affine geometry changes as guides, preserving
off-canvas points.

| Tool | Path edit |
| --- | --- |
| Pen | Click to add a corner, or drag to pull symmetric handles. Shift constrains to 45°. Click the first anchor to close. Command uses Direct Selection. Option exposes point conversion and dragging a smooth anchor with Option breaks its outgoing handle. Auto Add/Delete switches the cursor over an existing segment or anchor when starting an edit. |
| Freeform Pen | Fits cubic Béziers to the trace using Curve Fit tolerance. Bringing the end near the start closes a freehand trace. Magnetic mode follows edges between fastening points. |
| Curvature Pen | Creates curves through the clicked points and recalculates the tangents when a point moves. Double-click or Option-click toggles an anchor between smooth and corner. |
| Add Anchor Point | Adds a corner with retracted handles on a straight segment. Splits curved segments using de Casteljau subdivision. |
| Delete Anchor Point | Removes an anchor and refits the neighboring handles when two segments join. |
| Convert Point | Retracts handles on click, pulls symmetric handles when dragging an anchor, and moves individual handles independently. |
| Path Selection | Selects and moves whole subpaths. Shift adds to the selection, Option-drag duplicates it and Delete removes it. Its options bar sets how the selected contours combine with those before them and merges all contours. |
| Direct Selection | Moves anchors, handles or a segment's endpoints. Drag a marquee to pick anchors and hold Shift to add to the selection. |

`PathEditingTool` keeps provisional geometry in the AppKit overlay during a gesture and writes it on release.
Commands, tool switches and Undo discard a path drag while the pointer is down, but not an open
[transform](#transforming-a-path). For the Pen and Curvature Pen,
Return or Escape with the pointer up ends the open subpath and hides the active path. In Path Selection and Direct Selection, the arrows
move the selected geometry and handles by one document pixel (ten with Shift). As with Move, the axes are relative
to the document and each press commits one history step. The path outline remains visible across tool switches.
Undo and Redo between a contour’s anchors go on drawing it from the state they show, until it is ended.

With Magnetic on, click to start, then move or drag along an edge. Click to fasten a point, Delete
to step back, or hold Option to click a straight segment or drag freehand. Return fits an open
contour. Double-click or click the starting point to close it. Escape, Undo, commands, tool changes,
save and close discard an unfinished trace. Curve Fit applies to the whole trace on completion and
the tool records one history step. Path appends to the selected path or Work Path, and Shape
creates a new Shape layer. The pen's Width, Contrast and Frequency are independent of the lasso's.

Both tools request bounded regions of the visible layer composite on a worker. The compositor can
measure whole-layer alpha bounds for aligned layer effects when preparing a region. In exact 16-bit RGB
and Grayscale, the worker reads straight UInt16 composite samples and averages alpha-weighted
luma. In 32-bit RGB or Grayscale, it renders the composite in Float32 and converts it to the
8-bit display analysis image before deriving luma. Lab uses the display image of its RGB working
representation. Native CMYK uses the ICC display proof of the composite inks. Tracing leaves the
source pixels, masks and ink plates as they are. Native CMYK supports Path output.

The document engine can install, remove, enable, link and rasterize vector masks independently
of the pixel-mask target. Their commands are in [Interface](ui.md#vector-masks). Move Auto-Select tests both
enabled masks. Select Pixels loads the layer’s own alpha, independent of its masks. Linked masks travel with
whole-layer edits. Canvas-coordinate edits
such as Image Size and Crop remap both linked and unlinked masks, just as for pixel masks.
Affine transforms update placement. Perspective transforms retain the original Bézier controls
and their projective mapping.

Ungroup Layers can move a group’s vector mask to its sole child if the child has no vector mask.
For a pixel mask, `Availability.ungroup(for:)` requires a child without either mask and checks that
the gradient frame and group appearance stay the same. For example, a shadow could change shape if
the mask moved from the finished group to the layer casting it. In that case the group stays intact.
Eligible masks move together in document coordinates, with their stored samples and adjustments.

`EditorSession+Paths.swift` owns path commands and resolves pending edits before reading the document.
Path contours without an operation continue the preceding component. The first contour sets the component's
fill rule, which defaults to nonzero winding. Combine, Subtract, Intersect and Exclude start components and
apply their filled areas in order. Open contours close for area calculations. A leading Subtract starts
from full coverage unless the file supplies an initial fill. Fill Path, Make Selection and thumbnails
bound an initially filled path by the canvas. Make Shape carries that canvas boundary in shape space,
so moving the shape moves the boundary with it. Stroke Path, the editing overlay and contour selection
use the original Béziers.

Path Selection changes operations through `[Subpath].setting(_:for:)`. Each selected contour starts a component with
the chosen operation and the fill rule of the component it leaves. A contour that followed it there and isn't selected
restarts that component with its operation and rule, so it keeps its part. Contours that already combine as chosen
keep their stored values, and choosing what they have is no step. A first contour has nothing before it: Subtract on it
fills the canvas outside it in a document path, and nothing in a shape that has no canvas boundary. Merge replaces all
contours with `MergedContours`, the resolved boundary as closed cubic contours without operations, and clears the
initial fill, so an initially filled path ends at the canvas. It refuses contours that already are that outline and an
empty area. A shape merges in its own space and keeps its transform, paint, effects and masks. An operation moves a
shape's stroke to the edge of the whole area, so strokes along contours inside it disappear, and so does Merge.
`PathTools` in `ContourOperations.swift` gives the options bar, the session and the tool the same reasons.
A layer's locks and visibility matter only while its own outline is the target, not for a document path.

`PathOps` converts resolved area with feathering and ordinary selection modes, or traces the selection's
50% coverage edge while keeping the opposite winding of holes. Make Work Path replaces the pixel selection
with the traced path in one step. Fill Path offers feathering, antialiasing and an option to preserve pixel
alpha. It clips the result to the pixel selection, honors transparency locks and uses color luma on a mask.
Coverage is calculated within path bounds and the feather halo. Feathering on word masks and exact or floating-point
pixels retains fractional coverage through the blur and the selection intersection.

Stroke Path runs the selected brush along straight segments and flattened curves using its dab spacing, bypassing
pointer smoothing and interpolation. Simulate pressure follows arc length, tapering both ends of each open
subpath. Closed and point-only subpaths use full pressure. Stroke Path honors the current pixel or mask target and
commits once. Geometry and selection conversion work in native CMYK. Fill Path and Stroke Path require a
non-CMYK document.

Make ▸ Shape uses the active Work Path or saved path and the current shape fill, stroke, alignment and
antialiasing options. `PathOps.makeShape` makes one history entry and selects the new Shape layer. The
document path stays active. The new shape sits above the active layer in the same group or artboard.
An active artboard receives the shape as its top child. With no active layer the shape goes on top
at the root. The operation creates new content independently of the previous layer's locks, visibility,
mask and pixel selection. Native CMYK cannot hold editable shape layers.

### Shape layers and the path tools

`VectorOptions.penOutput`, the Path | Shape control of the three pen tools, says where a new contour goes. Path draws
the Work Path or the selected document path. With Shape, each new contour makes its own shape layer with the shape
tools' fill, stroke, alignment and antialiasing, and deselects the document path in the same step. Native CMYK
refuses Shape at the control, in `EditorSession.setPenOutput` and in the tool.

Every anchor of a shape is a history step, from the first, which makes the layer. Return, Escape, another tool and the
other output end the contour and keep the layer. One anchor draws nothing, so when drawing ends
`Tool.discardUnfinishedLayer` removes its layer. `EditorSession.endPendingToolEdits` calls it too, so no command, save
or export sees that layer, and the canvas does before it sends a press to another tool. `ToolContext.takeBackStep(adding:)` undoes the step when it is the current one, which leaves
it in Redo; otherwise a step deletes the layer. Undo and Redo between anchors go on drawing from the contour they show.

With no path or vector mask selected, the path tools edit the outline of the active curved shape layer, whichever of Path
and Shape is chosen. `ShapeOutline` maps the outline through `ShapeContent.transform` to document pixels and back, and
points an edit leaves alone keep their stored coordinates. A pixel or position lock and a hidden layer or group refuse.
Deleting the last segment deletes the layer. A linked mask stays where it is.

During a drag, pointer events only submit the outline to `ShapePreviewRenderer`, and `ShapeOutlineEditor` puts each
finished result into the live document, so the pixels follow a pointer that outruns the renderer. Release commits at
once when the preview already has the shape, when the whole outline moved by whole pixels, which moves the drawn
pixels, and when a box around the control points and the stroke's reach is small. Otherwise the event returns, the
gesture stays pending and the worker's result commits it (`ShapeOutlineEditor.finishLater`). A command, history
change, tool switch, new press or key that edits the path finishes it first. Keys, commands and Return in a transform
render inside the event. An outline too large for a layer is refused, after a release once the worker has found that
out. Cancelling a drag puts the original pixels back.

### Vector masks and the path tools

`Document.showPath` chooses a document path or, by its layer's ID, the active layer's vector mask. The choice
belongs to the active layer: another layer, a new mask or a document path ends it, and choosing a layer never makes
it. Undo and Redo keep it (`EditorSession.keepingSessionChoices`), because the recorded states can hold another
choice. Files don't store it.

While it lasts, the path tools, the contour operations and every command that reads `Document.activePath` use
`Document.vectorMaskPath`: the mask's outline in document pixels (`VectorMask.outline`), under the layer's ID and
name. Perspective is fitted with cubics to within 0.02 pixels, as for a shape. The outline is worked out once for
all copies of a mask, so reading it for every pointer event is cheap. The pens add their contours to the mask in
Path mode, and in Shape mode they make a layer.

`VectorMaskOutlineEditor` writes the edits. The edited mask stores its outline in document pixels without a
placement, and keeps its ID, name, link and enabled state. A drag submits each outline to a `PreviewWorker`, which
builds the mask (combining contours can take longer than a pointer event) and puts it in the live document. Release
writes one history step and cancelling puts the original mask back. Pixel and transparency locks refuse, as for
every vector mask command. Hidden layers and masks that are off can be edited. Merge bounds a mask that starts
filled by the canvas. Adding the first contour clears an empty mask's explicit fill so the
new contour determines its coverage. Removing the last contour resets the mask to reveal everything.

### Transforming a path

While a path tool is active, Free Transform, Edit ▸ Transform, the flips and Again act on what the tool edits: the
visible document path, the active layer's vector mask or the outline of its curved shape. The layer's pixels stay as they
are. Path Selection's selected contours or Direct Selection's selected anchors limit what moves, and with nothing selected
the whole path does. The pens and the anchor tools always take the whole path, because the anchor they mark is the last
one they touched. With no path to edit, the commands take the layers.

`PathTools.transformFacts` answers what there is and why it can't be transformed. `EditorSession.pathTransform` keeps the
answer for the menus and the options bar and is written only when it changes. Edit names the commands Free Transform Path
and Transform Path, or Points when some anchors of a contour move and others stay. A document path needs no unlocked
layer and works in native CMYK. A shape and a mask refuse as they do for their tools.

`PathTransformScope` holds the contours or anchors that move and the box around them: around the curves, or around the
anchors alone when only some of a contour move. Perspective and Distort need whole contours. A box with no width or
height, around a straight line or one anchor, isn't scaled that way and refuses them too. `PathPlacement` is the map from
the box to its corners. Affine maps move anchors and handles alike, so smooth anchors stay smooth. Perspective goes
through `ShapeProjection`, which keeps straight segments and fits curves to within 0.02 px, so they can get more anchors.
Contour operations and fill rules stay.

A pointer event works out the corners and the map and checks the rectangle around all control points against the
horizon and the coordinate limit. The overlay maps the path when it draws, or draws the last one that a `PreviewWorker`
fitted for perspective, which may trail the box. A shape and a mask follow through the same previews as in a drag of
their anchors, and their workers map the outline too.

Return, another tool, layer or path and any other command apply the transform as one history step. Escape and Undo put
back what was there. Deleting the path, its mask or its layer drops it. Delete does nothing while the box is open. Turns
and flips go around the middle of the box, with no pixel grid to stay on. Again shares the session's last transform with
layers.

## Crop

`CropTool` holds a movable, resizable frame. Straighten fits the largest centered box of the current
aspect ratio inside the image, aligning the drawn line to the nearest canvas axis. Escape cancels the
line first and then the frame. The Angle field edits the pending rotation. The composition overlay
draws within the frame in document coordinates while a drag or frame is pending.

Width and height specify output pixels. Together they set the frame ratio. A single dimension derives
the other from the frame, and zero resolution keeps the document’s value. Clear resets the output
fields. Return applies one history step when the output changes. Raster pixels, masks and the selection
use the combined inverse transform for a sized rotation, while guides, slices, samplers, artboards,
paths and editable layers follow the geometry of rotation, crop and Image Size. Pixel mask feather
radii scale with the image and canvas-edge feathering follows the output bounds. Turning off Delete
Cropped Pixels keeps off-canvas raster pixels and masks. Rotation and sizing require resampling support.

Return finishes pending selection matches and checks dimensions before submitting a large crop to
the worker. Save, group disclosure changes and tool switches finish a submitted crop first.
Escape and history changes cancel
one still on the worker. A submitted crop moves the current viewport center and publishes one history
step only if the document still matches its snapshot. An ordinary layer command leaves an unsubmitted
frame in place. Clipping rasters in their native format keeps their tile grid and shares whole retained
tiles. Only the portions of edge tiles outside the new canvas are cleared.

Native CMYK Crop translates the sparse ink rasters, then clips only boundary tiles when Delete
Cropped Pixels is on. Whole kept tiles share their allocations, including ink at zero coverage. Canvas
Size uses the same integer translation with the chosen anchor and retains off-canvas samples. Extension
color uses native swatch codes or an ICC separation of the chosen sRGB color. White is paper. The fill
goes beneath retained pixels on an eligible Background layer, or into a bottom Canvas Fill layer.
The Properties dimensions and orientation extend with the Background layer’s native recipe. Trim
uses the merged ink stack, checking tile rows for coverage or a difference from the merged upper-left
pixel. It skips absent or enclosed tiles when they cannot change the bounds. Straighten, rotation,
and width, height or resolution targets in the Crop tool require resampling support.

`GradientFillGeometry` carries a live fill’s center, direction and scale through canvas crop,
canvas size, image size, quarter-turn rotations and flips. Nonuniform resize keeps radial gradients
circular. Arbitrary canvas rotation and perspective crop bake the source into a finite raster before
resampling. Free Transform can operate on linked masks. To transform fill pixels directly, rasterize
the layer. Rasterize Layer keeps the masks separate. Applying the pixel mask bakes its coverage and
retains any vector mask.

## Perspective Crop

`PerspectiveCropTool` accepts a dragged rectangle or four corners placed in order around a plane. Drag the
corners to refine the plane and press Return to apply `ImageOps.perspectiveCrop`. Width and height at zero
use the longer opposite edge. Resolution at zero keeps the document’s value. Front Image copies the
active document’s dimensions and resolution. Clear resets the frame and dimensions.

`ImageMapping` and `ImageResampler` inverse-sample pixel layers, masks and the selection into the new
canvas. Text, shapes, Gradient Fill and Pattern Fill layers become pixels with a status notice. Solid fills, adjustments and layer effects
continue to render on the rectified stack. Samplers and slice bounds follow the homography. Guides that
cannot remain aligned to a canvas axis and paths that require a non-affine transform are cleared with a
notice. Perspective Crop supports Float32 rasters. Native CMYK is gated because the resampler cannot
resample the ink plates.
Ordinary commands discard a frame that has not been submitted with Return. Commands and tool switches
finish an already submitted crop before acting, and Undo and Redo cancel a crop still pending on the worker.
Expanding or collapsing a group finishes a submitted crop and preserves an unsubmitted frame.

## History

`History` (`Sources/ChromaCore/History/History.swift`) is a linear list of whole-`Document` snapshots. A
snapshot shares every unchanged tile with its neighbours, so an entry costs about the pixels its action touched.
Recording discards redo states and trims the oldest entries over `limit`, which is 60 unless Settings ▸ General says
otherwise.

`EditorSession` takes the limit from `GeneralPreferences` when it is created, and `AppModel` passes a change to every
open session, so an edit never reads the preference. Setting `limit` trims at once. `History.trim` removes only entries
before the current one, so the current state and every redo entry stay: after undoing far back, the list can hold more
than the limit until the next edit discards the redo entries. A limit change is not an entry and touches no document.

Restoring an entry keeps session choices that are not part of an edit: the current pixel aspect ratio and, for
a compatible CMYK document, the foreground and background inks. `isDirty` compares the current entry's
identity and the current pixel aspect ratio with their saved values. Both must match to clear the edited dot.

Snapshots (`HistorySnapshots`, `EditorSession+Snapshots.swift`) are named states kept beside the list until they are
deleted or the document closes. They share tiles as entries do and are not written to files. Restoring one records a
new entry, so Undo brings back what it replaced. That entry keeps the snapshot's `stateID`, and restoring a snapshot
whose `stateID` is the current entry's does nothing.

`EditorSession.newDocument(from:)` opens the current state, a step or a snapshot as an untitled document with one
entry. The two documents share tiles until either writes to them. The new one counts as edited until it is saved,
because no file holds it.

Treat `documentRevision`, `structureRevision`, `pixelRevision` and `historyRevision` as change tokens. Compare
them for equality; never rely on a step of exactly one.

## Dialog previews

A dialog with live preview calls `beginPreview()` (which passes the pending-edit boundary and remembers the
committed document), then `updatePreview { … }` for every slider step, which re-derives the document from that
base rather than from the previous step, then `endPreview(commit:)` with a name or `nil`. Controls report live
values through their binding and call `onCommit` once per gesture, so a dialog or panel edit is one history
step.

`LayerPreview` (`Dialogs/DialogChrome.swift`) does this for Filter and Image ▸ Adjustments. Its `Edit` has one closure
per target: pixels, mask and native CMYK plates. Each runs on a worker that reads the committed document, so it must not
touch the session. A newer value, turning the preview off, OK, Cancel or closing the dialog cancels its task, so
an older result never reaches the canvas. A replaced edit that can't stop at once goes on beside the newest. The newest
waits when two are still at work, and a value replaced while it waits is never worked out. When the final value isn't on the canvas yet,
OK waits for it on the worker too, ignores later slider reports, and closes the dialog once the step is recorded.
With Preview off, changing a parameter clears any previous preview error so OK can evaluate the new settings.

Filter and Image ▸ Adjustments use the selected layer thumbnail or mask thumbnail as their target.
Masks accept the grayscale adjustments Brightness/Contrast, Levels, Curves, Exposure, Invert, Posterize
and Threshold, including in CMYK documents. Color Halftone and the color adjustments require color pixels.
Cancellation stops between the tiles, source uploads and output regions of large work.
Last Filter applies the remembered parameters to the target selected when invoked.

## Adding a tool: checklist

1. Add the `ToolID` case, display name and symbol, and put it in its `Group.tools` list (or, for a tool already
   in the palette, remove it from `ToolID.unbuilt`); return the tool from its family's `make`.
2. Decide what it does in CMYK and say so in `ToolID.unavailableReason` and `ToolFactory.makeCMYK`
   (see "Adding a native-ink operation" in [Pixels and color](pixels-and-color.md)).
3. Options go in the family's options struct; the options bar edits them in
   `Sources/ChromaUI/Workspace/OptionsBar.swift`.
4. Respect layer locks, hidden layers, non-pixel layers, the selection and the paint target the way the
   existing tools do; the harnesses below check all of them.
5. Keep the event handler under the input budget on a large layer. If it cannot be, move the work to a worker
   and join the pending-edit boundary.
6. Both harnesses enumerate `ToolID.built`, so the new tool needs a category and gesture in
   `ToolTortureSupport.swift` and `ToolInvariantSweepSupport.swift`. Run both, and `ToolCatalogTests`.

## Tests that guard this

| Test | Catches |
| --- | --- |
| `Tests/ChromaIntegrationTests/ToolTortureTests.swift` | Every tool on every kind of layer, with commands interleaved mid-gesture and while pending: unsettled state, extra history steps, a command undone by a tool finishing |
| `Tests/ChromaIntegrationTests/ToolInvariantSweepTests.swift` | The same invariants from an independent harness, across tools × targets × gestures × interleavings |
| `Tests/ChromaGeometryTests/PendingToolStateWorkflowTests.swift` | Stale Move and Free Transform snapshots, and a Crop frame surviving layer commands but resetting on canvas resize |
| `Tests/ChromaGeometryTests/FreeTransformApplyTests.swift` | Return giving back control before a large layer is resampled, and which transforms are made inside the event; the preview, commands, Undo, gestures, deletion and Escape before the result lands; refused and stale results; the same bytes as an apply inside the event at each depth |
| `Tests/ChromaToolsTests/TransformNumbersTests.swift`, `Tests/ChromaGeometryTests/TransformNumbersWorkflowTests.swift`, `TransformReadoutTests.swift` | Free Transform's numbers against corners worked out separately, for every kind of layer; each reference point by hand and by number; exact turns and flips; refused and unfinished numbers; the pace of the fields during a drag |
| `Tests/ChromaCoreTests/WarpSurfaceTests.swift`, `Tests/ChromaToolsTests/WarpTests.swift`, `Tests/ChromaGeometryTests/WarpWorkflowTests.swift` | The patch against one evaluated separately, its net, folds and outlines; each preset's shape and its identity at zero; samples at each depth, across tiles and in split blocks; canvas previews against their commits with masks, groups, selections and folds; dragging, snapping, modes, numbers, Again, interruptions, reasons and the options bar |
| `Tests/ChromaGeometryTests/PathTransformTests.swift` | Free Transform, turns, flips and Again on paths, shapes and vector masks against points mapped separately: whole paths, contours and anchors, numbers, snapping, locks, native CMYK, combined contours, commands while the box is open |
| `Tests/ChromaGeometryTests/PendingShapeOutlineTests.swift` | A released outline of a large curved shape is left to the worker and a small one drawn inside the event; shapes far larger or smaller than their outline suggests; pixels, geometry, history, the saved file and each following command against a release that had finished; stale and oversized results |
| `Tests/ChromaPaintingTests/SelectionToolInterleavingTests.swift`, `Tests/ChromaGeometryTests/TypeEditingInterleavingTests.swift` | Selection, crop, navigation and type tools with commands during a gesture |
| `Tests/ChromaDocumentTests/CMYKInputOrderingTests.swift`, `CMYKCommandBoundaryTests.swift`, `Tests/ChromaPaintingTests/SemanticCanvasInputTests.swift` | Order of native-ink strokes, sampling and commands; gestures acting on what was captured at pointer-down |
| `Tests/ChromaDocumentTests/CMYKBrushParityTests.swift` | Mask parity with RGB, constrained and connected strokes, locked Eraser, queue ordering and target-specific options in both ink depths |
| `Tests/ChromaGeometryTests/PathSelectionContourTests.swift`, `ContourCommandTests.swift`, `Tests/ChromaCoreTests/ContourEditingTests.swift` | Path Selection's operations and Merge from the options bar on paths and shapes: coverage, component splits, refusals, Undo, files, commands during a drag |
| `Tests/ChromaGeometryTests/PathWorkflowTests.swift` | Path gestures, command interleaving, file-independent geometry, mode and depth support, winding, Fill Path and Stroke Path |
| `Tests/ChromaToolsTests/SelectionEdgeStrokesTests.swift`, `Tests/ChromaPaintingTests/SelectAndMaskBrushTests.swift` | Painted and erased parts of the detection band, agreement between scales and between the zoomed preview and the output, every output and mode, the dialog's brush, keys and undo with real events |
| `Tests/ChromaToolsTests/SelectionRefineTests.swift`, `Tests/ChromaPaintingTests/SelectAndMaskWorkflowTests.swift` | Select and Mask's refinement curve and order, each output as one undoable step, and the Free Transform checkbox state |
| `Tests/ChromaToolsTests/ColorRangeTests.swift` | Color Range's coverage against a plain reference in 8, 16 and 32 bits: one color, several, removed, inverted; the limit on samples; the sampled average |
| `Tests/ChromaGeometryTests/MoveTargetingTests.swift` | Layer and Group targets (nested groups, artboards, hidden, locked and empty layers), Expand Layer Group on Click, the hover outline matching the click |
| `Tests/ChromaGeometryTests/MoveSelectedLayersTests.swift` | What a nudge or a drag moves with one or several rows selected, in every mode and depth: hidden and locked rows, groups, boards, one row's lifted pixels, the selection, Undo, and the same layers as the Free Transform box |
| `Tests/ChromaGeometryTests/ArtboardWorkflowTests.swift` | Board creation, motion, resizing, mode gates, interrupted edits, history and batch export |
| `Tests/ChromaGeometryTests/AnnotationToolTests.swift` | Color Sampler, Ruler, Slice and Slice Select steps, commands mid-drag, every mode, geometry carrying samplers and slices, sampler readings, Straighten Layer, Export Slices |
| `Tests/ChromaCoreTests/HistorySnapshotTests.swift`, `Tests/ChromaPaintingTests/HistorySnapshotWorkflowTests.swift` | Snapshots and new documents from a state in every mode: unfinished edits, undo around a restore, pixels copied or kept, edits reaching the other document |
| `Tests/ChromaDocumentTests/DocumentSaveOrderingTests.swift` | Destination ordering across sessions and quit-time review after a save or Undo |
| `Tests/ChromaToolsTests/BrushTiltTests.swift`, `Tests/ChromaPaintingTests/BrushTiltWorkflowTests.swift` | Strokes changing with the tilt switches off, the tip a tilt gives in every storage, preview against result, Undo and Redo |
| `Tests/ChromaToolsTests/BrushWorkerTests.swift`, `PaintInterleavingTests.swift` | Lost or reordered brush samples, worker cancellation |
| `Tests/ChromaIntegrationTests/ToolTortureTiming.swift` (opt-in) | Main-thread cost per input event for every tool |
