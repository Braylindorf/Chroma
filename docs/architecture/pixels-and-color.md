# Pixels and color

Read this before changing pixel access, paint destinations, channel depth or color conversion.
For the path from tile storage to the display, see [Rendering](rendering.md). For channel encodings on
disk, see [Files](files.md).

## Coordinates and placement

Document coordinates count pixels from the top left, with y increasing downward. The viewport maps these
coordinates into flipped view points. Zoom, rotation and pixel aspect belong to the view transform.
Changing pixel aspect changes the displayed width of a pixel without resampling a layer.
See [`Viewport.transform(viewSize:)`](../../Sources/ChromaCore/Model/Viewport.swift) and [`EditorSession.setPixelAspectRatio`](../../Sources/ChromaUI/Session/EditorSession+Mode.swift).

An RGB raster has an integer offset. Subtract it from the document position to obtain a surface position.
For example, a layer at (10, 20) stores document pixel (9, 20) at local (−1, 0), in tile (−1, 0).
Use the floor-based tile traversal for negative coordinates. Use `read(documentRect:)`,
`write(_:atDocument:)` or `modify(documentRect:_:)` when the caller already has document coordinates.
See [`RasterContent`](../../Sources/ChromaCore/Model/Layer.swift) and [`TiledSurface.tileCoords(covering:)`](../../Sources/ChromaCore/Pixels/TiledSurface.swift).

Change a layer through [`Document.updateLayer`](../../Sources/ChromaCore/Model/Document.swift) and [`Layer.withRaster`](../../Sources/ChromaCore/Model/Layer.swift) or `withPixels`.
Pattern-matching a raster out of `layer.content`, editing it and assigning it back forces a copy of
every existing tile you write. For native inks, use [`Layer.withInks`](../../Sources/ChromaCore/CMYK/CMYKRaster.swift) and `CMYKRaster.edit(_:_:)` in document coordinates.

## Mode, depth and tile storage

A new document defaults to eight-bit RGB, sRGB and square pixels (`.rgba8`). Deeper channels cost two to
four times the tile memory, so they are opt-in. [`RasterContent.init(buffer:at:format:)`](../../Sources/ChromaCore/Model/Layer.swift) defaults to `.rgba16f`.
For an RGB-backed layer, use [`doc.makeRaster(_:at:)`](../../Sources/ChromaCore/Model/Document.swift) or pass `doc.pixelFormat` explicitly.

The depth menu follows [`ColorMode.supportedDepths`](../../Sources/ChromaCore/Model/ColorMode.swift).
`ColorMode.pixelFormat(for:)` selects straight UInt16 for 16-bit RGB, Grayscale and Lab carriers. CMYK selects its own allocation from
[`CMYKFormat`](../../Sources/ChromaCore/CMYK/CMYKTile.swift).
[`Document.convertPixelFormat(to:)`](../../Sources/ChromaCore/Model/Document.swift) converts tiles and
caches into the requested representation and widens layer masks for UInt16 storage.

| Mode | Bits per channel | What a raster layer owns |
| --- | --- | --- |
| RGB | 8 / 16 / 32 | The surface holds straight RGBA8, straight RGBA16U or premultiplied RGBA32F, respectively. |
| Grayscale | 8 / 16 / 32 | The same RGBA formats carry equal color channels and separate coverage. At 8 and 16 bits each channel stores the gray ICC device code. |
| Bitmap | 1 | RGBA8 holds black or white with coverage. Packed one-bit rows are a file encoding. |
| Lab | 8 / 16 | Straight RGBA8 or RGBA16U holds working RGB. Older native documents can carry half-float RGB. |
| CMYK | 8 / 16 | A sparse ink raster holds positive integer C, M, Y, K and independent coverage at the chosen depth. |

[`ColorMode.constrained`](../../Sources/ChromaCore/Model/ModeColor.swift) preserves coverage, uses the legacy luma for 32-bit Grayscale,
thresholds Bitmap at 0.5 and clamps authored Lab colors to 0…1 in the RGB carrier.
[`Document.constrainEdits`](../../Sources/ChromaCore/Model/ModeColor.swift) revisits changed Grayscale and Bitmap tiles after edits,
including exact UInt16 tiles and their straight color under zero alpha. Neutral Gray codes and
untouched tiles retain their storage and versions. The same projection applies to authored paint in
fills, text, shapes, artboard backgrounds, layer effects, Black & White tints, Photo Filter colors and
Gradient Map stops.
[`Document.convertingLabMode`](../../Sources/ChromaCore/Model/LabProjection.swift) validates the RGB carrier with
`.openPreserving` and skips the Lab round trip when returning to RGB with the same carrier ICC.
`LabProjection` passes straight colors through PrismColor D50 Lab using Color Settings intent and black point compensation.
The packed path keeps Lab at Float32 between legs, carries coverage separately and quantizes once into the destination carrier.
The carrier limits gamut and precision. [`SamplerReading.labTransform`](../../Sources/ChromaUI/Panels/ColorSamplerReadings.swift)
uses relative colorimetric Lab with black point compensation off. Color Samplers and Info show Lab channels
when the conversion succeeds and omit them in Bitmap.

## Alpha and precision at the API boundary

| Value or API | Contract |
| --- | --- |
| [`RGBA`](../../Sources/ChromaCore/Foundation/Color.swift) | A color has straight RGB and alpha. Use `premultiplied` and `init(premultiplied:)` at an associated-color boundary. |
| [`PixelBuffer`](../../Sources/ChromaCore/Pixels/PixelBuffer.swift) | The working buffer exposes row-major premultiplied Float16 RGBA, eight bytes per pixel. Large constant fills can defer allocation until materialization. Its Core Graphics drawing helper `withCGContext` defaults to y-down. |
| [`PixelFormat.rgba8`](../../Sources/ChromaCore/Pixels/TileStorage.swift) | Four bytes hold straight device codes and independent coverage. Reading a working pixel associates RGB. Writing a working pixel unassociates, saturates and rounds, clearing the pixel if alpha rounds to zero. |
| [`PixelFormat.rgba16f`](../../Sources/ChromaCore/Pixels/TileStorage.swift) | Eight bytes hold premultiplied Float16 RGBA. These bytes match the working buffer representation. |
| [`PixelFormat.rgba16u`](../../Sources/ChromaCore/Pixels/TileStorage.swift) | Eight bytes hold little-endian straight UInt16 RGBA. All channels use 0…65535, alpha is independent linear coverage, and Gray repeats its device code in R, G and B. Raw tiles preserve color at zero alpha. |
| [`PixelFormat.rgba32f`](../../Sources/ChromaCore/Pixels/TileStorage.swift) | Sixteen bytes hold premultiplied Float32 RGBA. A trip through a working buffer rounds components to half precision. |

A `PixelBuffer` read from a CMYK layer or composite carries display color. For native plate values read
`CMYKRaster.sample(at:)` on the layer or `Document.mergedInks` on the composite.

[`RasterContent.readFloatPixels`](../../Sources/ChromaCore/Pixels/FloatRaster.swift) reads associated Float32 values
from `.rgba32f` and `.rgba16u` in document coordinates. `writeFloatPixels` requires `.rgba32f` and its
selection overload weights changed pixels by coverage. Read raw UInt16 words to retain color at zero alpha.
For raw tile access, select the decoder from the tile’s own format.
[`Tile.pixels`](../../Sources/ChromaCore/Pixels/TiledSurface.swift) allocates and converts to Float16 for compatibility.
Use `withUnsafeBytes` and `format` in hot paths. [`PixelConversion`](../../Sources/ChromaCore/Pixels/TileStorage.swift) supplies the conversions.

Raw RGBA8 imported from a file can contain color under zero alpha. A lossless native round trip reads
and writes the original bytes. Re-encoding even an unchanged pixel through a premultiplied working
buffer can discard that hidden color. See [`rgba8NonuniformRoundTripPreservesLowAlphaAndHiddenColor`](../../Tests/ChromaIOTests/NativeV12Tests.swift).

For a materialized working buffer the component layout matches Metal `rgba16Float` and Core Graphics
16-bit float, premultiplied-last, little-endian. RGB tile textures instead use the format of their own
allocation (`rgba8Unorm`, `rgba16Float`, `rgba16Unorm` or `rgba32Float`). See [`PixelBuffer`](../../Sources/ChromaCore/Pixels/PixelBuffer.swift)
and [`LayerTextureStore.binding`](../../Sources/ChromaRender/Compositor/LayerTextureCache.swift).

Same-ICC storage changes expand 8-bit straight codes by 257 or narrow UInt16 codes to the nearest
multiple of 257, including RGB beneath zero alpha. Encoding into half-float associates RGB at Float32
precision and rounds the associated channels and alpha to binary16, so hidden color becomes zero.
Widening half-float unassociates at Float32 and rounds to UInt16, with zero RGB at zero alpha. Mode
and profile conversions into 16-bit RGB, Grayscale or Lab target UInt16. Layer mask bytes widen by 257,
and masks narrow to bytes for 8-bit and Bitmap storage. A 32-bit document supports both byte and
word masks independently of its Float32 pixel storage.

Leaving exact storage through Bitmap or 32-bit Grayscale projects the actual source samples
before writing the destination representation. Bitmap uses the legacy working-space luma threshold
at 0.5, with alpha rounded to a byte. RGB32 widens associated samples directly.
Grayscale32 from RGB uses the legacy encoded luma, and managed Gray32 uses the matching RGB carrier
with the original neutral device code. Computations retain alpha until the destination store.
Associated destinations clear hidden color. The Bitmap projection clears pixels whose coverage
rounds to zero. These conversions round word layer masks to bytes.

Exact-raster `contentBounds()` follows alpha for visibility. `losslessBounds()` follows any nonzero
word, and `planeBounds()` includes an imported raster's `declaredExtent` and its zero borders.
The declared extent is surface-local so moving the raster moves its rectangle and samples together.
Missing pixels read as four zero words. Pruning drops only all-zero tiles in this format.

## Ownership, versions and masks

[`TiledSurface`](../../Sources/ChromaCore/Pixels/TiledSurface.swift) stores a sparse dictionary of 256 × 256 tiles. Missing tiles read clear.
Copying a tile shares its page-aligned allocation. A write detaches shared or interned storage before
mutation. [`TileStorage.interned`](../../Sources/ChromaCore/Pixels/TileStorage.swift) recognizes a constant pixel, including both halves of an
RGBA32F pixel, and shares its allocation across equal tiles of the same format.

An alias into unified memory needs an owner until the GPU finishes reading. The no-copy Metal binding in
[`LayerTextureStore.binding`](../../Sources/ChromaRender/Compositor/LayerTextureCache.swift) keeps the tile storage alive through the buffer’s deallocator.
Retaining the storage also forces a later writer to detach. [`CMYKTileBinding`](../../Sources/ChromaRender/CMYK/CMYKTileBinding.swift) applies
the same lifetime rule to the ink and coverage views. Cache eviction alone cannot authorize a CPU write.

| Change detector | Consumers and meaning |
| --- | --- |
| [`Tile.version`](../../Sources/ChromaCore/Pixels/TiledSurface.swift) | An edited tile gets a fresh version. [`LayerTextureStore`](../../Sources/ChromaRender/Compositor/LayerTextureCache.swift) uses it for nonuniform tile uploads. Uniform entries use format and pixel bits. |
| [`TiledSurface.storageRevision`](../../Sources/ChromaCore/Pixels/TiledSurface.swift) | [`CompositeDamage.update`](../../Sources/ChromaRender/Compositor/Compositor+Damage.swift) checks the surface revision before comparing tile versions inside the supplied bounds. [`PaintDestination.Revision`](../../Sources/ChromaTools/Paint/PaintPixels.swift) includes placement and format when validating an RGB worker result. |
| [`CMYKRaster.revision`](../../Sources/ChromaCore/CMYK/CMYKRaster.swift) | [`CMYKBrush.publish`](../../Sources/ChromaTools/Paint/CMYKPaint.swift) checks the destination revision before publishing paint. [`CMYKCanvas`](../../Sources/ChromaRender/CMYK/CMYKCanvas.swift) uses revision and placement to narrow comparisons to changed ink tiles. |
| [`LayerMask.revision`](../../Sources/ChromaCore/Model/Layer.swift) | Call `touch()` after editing mask bytes. Texture lookup uses revision and crop. Coarse levels also depend on placement and outside coverage. See [`LayerPyramid`](../../Sources/ChromaRender/Compositor/LayerPyramid.swift). |
| [`LayerMask.identity`](../../Sources/ChromaCore/Model/Layer.swift) | Painting and copy-on-write preserve identity. Replacing the mask changes it. [`CanvasGestureInput`](../../Sources/ChromaTools/Core/CanvasGestureInput.swift) captures this value so delayed input can detect a replacement on the same layer. |

[`Document.selection`](../../Sources/ChromaCore/Model/Document.swift) is optional. With no selection the operation can affect its full target.
[`Selection.coverage`](../../Sources/ChromaCore/Selection/Selection.swift) supplies fractional coverage from the byte mask. A value of 255 selects
fully. A layer mask uses 255 to reveal. [`LayerMask.value(atDocument:)`](../../Sources/ChromaCore/Model/Layer.swift) subtracts its own origin and
returns `defaultValue` outside the stored rectangle. The mask’s link flag controls movement with the layer.

For worker edits, `Layer.editTree` visits a subtree in place, moving sibling arrays out and back to
keep call stack use independent of group depth. Ink compositing keeps pending group rows on an
explicit stack because channel encoders can request a row from any worker.

## RGB working profiles

[`Document.colorProfile`](../../Sources/ChromaCore/Model/Document.swift) owns a
[`WorkingColorProfile`](../../Sources/ChromaCore/Foundation/WorkingColorProfile.swift). PrismColor's
`ICCProfile` keeps the payload and its SHA-256 digest. Assignment origin and the PSD untagged flag
are separate metadata. `Document.colorSpace` exposes an Apple representation of the same profile.
`WorkingColorProfile.cgColorSpace` uses the named macOS color-space handle when the ICC digest matches
a system profile. RGB Float32 stores extended values in the working space.

[`Document.assigningRGBProfile`](../../Sources/ChromaCore/Model/Document+RGBProfile.swift) changes
only profile metadata. `convertingRGBProfile` uses Chroma's PrismColor policy (`ICCPolicy.chroma`) with
relative colorimetric intent and ISO 18619 black point compensation by default. `Document.applyingProfileConversion`
uses [`Exact16ColorConversion.makeTransform`](../../Sources/ChromaCore/Pixels/Exact16ColorConversion.swift)
to preflight RGB and managed Gray device conversions. It throws with the reason if the profile pair requires
ColorSync fallback, even when `ProfileGate.decide` allows the destination. `LabProjection` and
`InkColorTransform` can use ColorSync fallback.

The device conversion transforms straight channels, including hidden color in integer tiles, and carries coverage
separately. Editable colors in solid fills, Gradient Fill stops, artboards, text, shapes, color-bearing adjustments and effects follow
the raster conversion. Pattern Fill converts its shared pixel tile through the raster’s packed device-code path. Blend modes, interpolation and adjustments evaluate in the working space, so the composite
can change after conversion. `Exact16ColorConversion` handles packed tiles for profile changes, Lab projection and
`RasterContent.transferring`. Its transfer path uses `ICCConversion.linearRGB` for owned transforms into linear
RGB Float32, preserving values outside 0…1.

`WorkingColorProfile.requireRGB` checks 32-bit display and export as `.openPreserving`, like an open
that preserves an encoded profile and depth. For creation, assignment and Convert to Profile with a 32-bit
RGB destination, the policy requires a linear profile. Convert to Profile can lower 32-bit RGB to 16-bit CMYK.
[HDR interchange](files.md#hdr-interchange) opens linear Float32 RGB in the file’s primaries and exports
OpenEXR or Radiance in linear light.
`ProfileGate` requires a built `CMYKProfile` for CMYK destinations, as described in [Interface](ui.md#color-profiles).

## Grayscale working profiles

At 8 and 16 bits, `Document.colorProfile` holds the exact gray ICC and its origin. The stored
neutral channel is a device code. [`GrayWorkingSpace`](../../Sources/ChromaCore/Foundation/GrayWorkingSpace.swift)
builds an RGB carrier with three matching curves, reusing an eligible sampled `kTRC` or sampling the neutral
response. Core Graphics drawing and RGB-only encoders use the carrier's primaries and curves. The canvas
evaluates the assigned one-channel ICC directly after compositing, as described in
[Rendering](rendering.md#rgb-and-grayscale-presentation).

[`Document.grayCodeFromInterface`](../../Sources/ChromaCore/Model/ModeColor.swift) uses `GrayWorkingSpace.chromeColor`
to encode entering sRGB picks, presets and descriptor colors, including neutrals. It uses the relative colorimetric
pair with ISO 18619 black point compensation and Chroma's policy when available, and the uncompensated
relative pair otherwise. `Document.constrainColor` preserves neutral device codes and projects chromatic working
colors with relative intent and compensation off. The edit pass checks tile versions, skips uniform neutral tiles
and keeps straight RGBA8 color independent of coverage. For incoming rasters, see
[Paste, Place and clipboard precision](files.md#paste-place-and-clipboard-precision).

[`Document.convertingGrayProfile`](../../Sources/ChromaCore/Model/Document+GrayProfile.swift) shares the RGB
device conversion for rasters and authored colors. Assign updates metadata and keeps codes.
[`EditorSession.changeMode`](../../Sources/ChromaUI/Session/EditorSession+ProfileCommands.swift) uses an eligible
Color Settings destination and its intent and compensation for RGB ↔ managed Grayscale. Without an eligible
destination, `Document.grayModeDestination` selects Generic Gray on entry and sRGB on exit to RGB, and
keeps the assigned Gray ICC for depth changes within managed Grayscale. In this fallback,
[`EditorSession.convertMode`](../../Sources/ChromaUI/Session/EditorSession+Mode.swift) forwards Color Settings
intent and compensation. Grayscale at 32 bits uses the extended encoded RGB working representation.

## Native inks and ICC profiles

A CMYK document owns real process channels and an ICC profile. Different ink recipes can display the same
RGB color, so converting a preview back to ink would lose that distinction.

The paint swatches are ink recipes (`Document.foregroundInk` and `backgroundInk`). The Color panel's square,
hue strip and RGB, HSB and Grayscale sliders pick an sRGB color and separate it into a new recipe through
[`InkPreviewTransforms`](../../Sources/ChromaUI/Session/EditorSession+Inks.swift), which also produces the chips’ press
previews. Its Lab sliders separate the Lab value through the document's profile. Its CMYK sliders and the ink dialog edit
exact codes: a slider changes one code and leaves the other three alone. Nothing rederives a recipe from its preview.

Use [`Document.inkFormat`](../../Sources/ChromaCore/CMYK/CMYKRaster.swift) to recognize a native-ink document and obtain its
eight- or sixteen-bit format. Use `validateInkStack()` when the contents also need validation.

[`CMYKTile`](../../Sources/ChromaCore/CMYK/CMYKTile.swift) stores interleaved process codes followed by a separate alpha plane in one
copy-on-write allocation. [`CMYKSample`](../../Sources/ChromaCore/CMYK/CMYKTile.swift) represents the four codes and coverage as unsigned
values in the format’s range (0–255 or 0–65535). Zero ink at full coverage is paper. Full K at full
coverage is process black. A zero-coverage pixel can still have nonzero inks. Preserve those codes in
lossless layer operations. [`CMYKRaster.losslessBounds`](../../Sources/ChromaCore/CMYK/CMYKRaster.swift) includes them when finding extents.

[`Document.validateInkStack`](../../Sources/ChromaCore/CMYK/CMYKCompositeSample.swift) requires the profile, matching raster formats, valid
swatch codes and finite unit-range layer and fill opacity. Ink layers use Normal. Groups use Normal or
Pass Through. Both support masks and clipping. Nonempty effects and other layer content fail validation.
[`Document.mergedInks`](../../Sources/ChromaCore/CMYK/CMYKCompositeSample.swift) applies visibility, mask, opacity and fill during compositing.

[`CMYKProfile`](../../Sources/ChromaCore/CMYK/CMYKProfile.swift) uses PrismColor's `ICCProfile` and `AppleProfile`
to inspect the ICC header and tags, verify through ColorSync and retain the original bytes. Chroma stores their digest, ColorSync display name and
embedded, assigned or assumed origin. [`EditorSession.assignInkProfile`](../../Sources/ChromaUI/Session/EditorSession+Inks.swift)
changes the interpretation of existing codes.

[`InkColorTransform`](../../Sources/ChromaCore/CMYK/InkColorTransform.swift) uses PrismColor's `ColorConversion`
with Chroma's policy. `InkConversionSettings` selects the intent and ISO 18619
black point compensation, defaulting to relative colorimetric with compensation on. Pickers, swatch
and native previews use those defaults. [`CMYKProfile.gamutDistance`](../../Sources/ChromaCore/CMYK/CMYKProfile.swift)
compares the requested sRGB and quantized ink separation directly in D50 Lab with relative colorimetric intent
and black point compensation off. [`InkColorDialog`](../../Sources/ChromaUI/Dialogs/InkDialogs.swift) warns above a CIE76 distance of 2.
`InkColorTransform.route` identifies owned evaluation or ColorSync fallback with its reason. PrismColor applies
ISO 18619 over ColorSync legs when compensation is on and the intent is non-absolute.
For relative colorimetric separations from RGB or Gray, `InkConversionSettings.options` requests `paperWhite: .zeroInk`
to map exact device white to unprinted paper.
On the relative route, Chroma preserves zero ink between press profiles and restores exact RGB white for
ColorSync paper proofs. PrismColor handles that white endpoint on its owned proof route.

[`Document.convertedInks`](../../Sources/ChromaCore/CMYK/CMYKConversion.swift) writes packed straight
color into destination tiles, handles coverage separately and rescales depth directly for matching ICC bytes.
It uses [`Tile.separateExact16`](../../Sources/ChromaCore/CMYK/Exact16InkConversion.swift) for UInt16 tiles.
Display conversion uses separate color-managed textures. See [Rendering](rendering.md#native-ink-display).

[`Document.convertedFromInks`](../../Sources/ChromaCore/CMYK/CMYKToRGB.swift) sends packed plates to PrismColor
at their source depth. It selects `convertedFromInksExactly` for a 16-bit destination or when `prefersExactInkProof`
is set. The exact integer path uses [`CMYKTile.proofExact`](../../Sources/ChromaCore/CMYK/Exact16InkConversion.swift)
to retain converted color from nonzero recipes at zero coverage. The associated-sample path clears hidden color,
including when it writes back to bytes. Coverage becomes alpha in both paths.

[`EditorSession.convertInks(toWorking:mode:depth:settings:)`](../../Sources/ChromaUI/Session/EditorSession+ProfileCommands.swift)
proofs directly into the selected RGB or managed Gray ICC on the exact path. Its other Gray path proofs through
half-float Adobe RGB before converting to the selected Gray ICC. On the fallback mode route,
`EditorSession.convertMode` proofs to Generic Gray for exact managed Gray output and derives an assumed Gray ICC
from the RGB proof for the legacy 8-bit projection. Bitmap thresholds the RGB proof, using a Float32 intermediate
when `prefersExactInkProof` is set. CMYK-to-Lab proofs to RGB at the requested Lab depth and then calls
`Document.convertingLabMode`. Overlapping translucent layers remain editable and blend in the destination space,
so their composite can differ from a merged ink proof.

See [Editing](editing.md#pending-state-and-the-command-boundary) for the profile and mode conversion worker,
undo publication and the flattened CMYK copy.

Native CMYK Paint Bucket compares the maximum difference across coverage and the four associated
ink channels. Current-layer matching multiplies each straight ink code by coverage and normalizes
by the square of the channel maximum. This gives both bit depths the same 0–255 tolerance scale
and treats all zero-coverage pixels as equivalent. Sample All Layers compares associated values
from the merged stack and writes only to the active layer. Paint Bucket fills plates in
Normal blend mode. It matches stored coverage and applies the selected blend mode on a layer
mask. See [brush and area workers](editing.md#workers) for the input and history paths.

## Adding a native-ink operation

Add support at the UI, dispatch and engine boundaries together. Enabling a menu item is insufficient
when the tool factory cannot edit plates or a command can still invoke an RGB-only implementation.

| Boundary | Where the decision lives |
| --- | --- |
| Tool availability and dispatch | [`ToolID.unavailableReason`](../../Sources/ChromaTools/Paint/CMYKTools.swift) and [`ToolFactory.makeCMYK`](../../Sources/ChromaTools/Paint/CMYKTools.swift) admit brush, pencil, eraser, eyedropper and bucket. Move, Hand, Zoom, Rotate View, the four marquees, Lasso, Polygonal Lasso, Magnetic Lasso, Selection Brush, Object Selection, Crop, the six Pen tools, Path Selection, Direct Selection, Color Sampler, Ruler, Slice and Slice Select reuse the ordinary implementations (the Info panel reads `Document.mergedInks`, or the active layer’s inks with Sample All Layers off; Straighten Layer stays gated as a transform). Other IDs reach an unavailable tool. [`EditorSession`](../../Sources/ChromaUI/Session/EditorSession.swift) selects the factory for the destination. |
| Commands | [`InkOperation.reason`](../../Sources/ChromaCore/CMYK/InkCapabilities.swift) provides the explanation for menus and dispatch. [`EditorSession.allows`](../../Sources/ChromaUI/Session/EditorSession+Inks.swift) checks the live document. Invert and Posterize call [`CMYKRaster.apply`](../../Sources/ChromaCore/CMYK/InkCapabilities.swift) on native codes. Filters, other adjustments, Free Transform, effects, adjustment/fill layers, patterns, color selections and selection strokes have gates. |
| Clipboard edits | [`Document.copyingInks`](../../Sources/ChromaCore/CMYK/CMYKClipboardEditing.swift) copies an active raster or composites visible plates for Copy Merged. Active-layer Copy retains hidden ink wherever selection coverage is nonzero. Cut and Clear erase every channel at full coverage and reduce alpha only at feathered edges. Copy Merged applies layer masks, opacity and fill and discards hidden inks. See [Paste, Place and clipboard precision](files.md#paste-place-and-clipboard-precision). |
| Merge and flatten | [`Document.rasterizingInks`](../../Sources/ChromaCore/CMYK/CMYKLayerEditing.swift) composites native plates in parallel tiles using the same source-over as sampling. Merge Down bakes the selected siblings within their parent. Merge Visible combines visible top-level layers. Merges include allocated ink outside the canvas and share the original tiles for a lone full-strength unmasked raster, preserving its hidden inks. Recomposited pixels with zero coverage are clear. Flatten Image crops to the canvas and composites over paper (zero ink, full coverage). |
| Apply Layer Mask | [`Document.applyInkLayerMask`](../../Sources/ChromaCore/CMYK/CMYKLayerEditing.swift) multiplies alpha by the pixel mask, rounding once to the raster’s depth. It retains every ink code and leaves the vector mask editable. Pixels and transparency locks gate the command. |
| Layer placement | Move, arrow nudges, Align and Distribute translate native ink layers and groups in whole pixels. Whole-layer edits change raster and linked mask placement while sharing the original tiles. Auto-Select and snapping read native alpha. Free Transform and its handles and fields require RGB-backed layers. See [Move tool targeting](editing.md#move-tool-targeting) and [Align and distribute layers](editing.md#align-and-distribute-layers). |
| Canvas geometry | Crop, Canvas Size and Trim operate on native 8- and 16-bit plates. Their availability is independent of resampling and rotation. See [Crop and canvas geometry](editing.md#crop). |
| Export | [`ExportFormat.unavailableReason(in:)`](../../Sources/ChromaIO/DocumentIO.swift) admits Chroma, PSD, TIFF and JPEG. `DocumentIO.exportInks` checks the format, requires actual size and an embedded working ICC, and calls a plate-aware writer. See [CMYK interchange](files.md#cmyk-interchange). |

## Tests that guard this

| Test file | What it catches |
| --- | --- |
| [PixelFormatTests.swift](../../Tests/ChromaCoreTests/PixelFormatTests.swift) | `retainedStorageIsNeverMutated` checks a live alias across a write. |
| [MemoryTileTests.swift](../../Tests/ChromaCoreTests/MemoryTileTests.swift) | `uniformTilesShareStorageAndPreserveExactBitsAfterMutation` checks interning and detachment. |
| [ColorModeWorkflowTests.swift](../../Tests/ChromaDocumentTests/ColorModeWorkflowTests.swift) | `brushFillAndPasteConstrainColor` exercises mode projection through editing commands. |
| [NativeCMYKWorkflowTests.swift](../../Tests/ChromaDocumentTests/NativeCMYKWorkflowTests.swift) | `maskPaintKeepsEveryInk` verifies plate preservation when painting the layer mask at both depths. `profileConvertIsAtomicAndUndoable` and `commandSafetyAndProcessAdjustments` exercise profile and command boundaries. |
| [ICCConversionParityTests.swift](../../Tests/ChromaCoreTests/ICCConversionParityTests.swift) | Checks exact paper endpoints, hidden inks, and fixed Generic CMYK patches, neutral ramp and black-ink ramp. |
| [CMYKCommandAvailabilityTests.swift](../../Tests/ChromaDocumentTests/CMYKCommandAvailabilityTests.swift) | `quickExportAvailabilityMatchesNativeWriter` checks the shared format gate and Quick Export’s rejection of native CMYK PNG. |

## Vector mask coverage

A layer can carry a pixel mask and a separate editable vector mask. The vector mask
fills its contours using nonzero winding. Open contours close for filling. An empty mask
reveals everything unless it has no contours and explicitly starts with zero coverage.
A nonempty path with no filled area reveals nothing.
`LayerCoverage` multiplies the two enabled masks. Raster crops use byte coverage at 8-bit
depth and word coverage at 16 and 32 bits. At reduced zoom, a sample where both masks
vary averages their combined document-pixel coverage. Native CMYK composites apply that
coverage to alpha while preserving the original plate samples.
