# Files and interchange

Read this before changing Open, Save, Export, a file-format field or quit-time save handling.
[Pixels and color](pixels-and-color.md) covers the in-memory representations. [Rendering](rendering.md)
covers composite production, and [Editing](editing.md) covers the pending-edit boundary.

## Follow a file command

[`DocumentIO.chromaType`](../../Sources/ChromaIO/DocumentIO.swift) exports `com.bsuite.chroma.document`.
Keep the identifier, extension and document-type registrations in [Info.plist](../../Resources/Info.plist) consistent with the IO entry points.

| User action | Route |
| --- | --- |
| Open | [`DocumentActions.showOpenPanel`](../../Sources/ChromaUI/App/DocumentActions.swift) uses `DocumentIO.readableTypes` and sends its URLs to `DocumentActions.open`. Finder and Open Recent use the same serialized chooser. [`AppModel.open`](../../Sources/ChromaUI/Session/AppModel.swift) finds the window that already has the file, however its path is spelled. `openInBackground` reads single files on a worker, as `open(_:choice:)` does selected pages and layer stacks. Files open one at a time, in order. [`DocumentIO.read(from:)`](../../Sources/ChromaIO/DocumentIO.swift) routes Chroma and PSD/PSB by extension or signature. Other input goes to `RasterIO`, which recognizes [HDR files](#hdr-interchange) and tries direct 16-bit rows before general ImageIO import. |
| Save | [`DocumentActions.save`](../../Sources/ChromaUI/App/DocumentActions.swift) uses the pending save target for that session, otherwise checks in-place eligibility and `SaveFormat(url:)`. Chroma, PSD and PSB save in place when the extension matches the container. New documents, flat imports (including CMYK JPEG) and layered files with discarded channels, unsupported layer records or lost document data go through Save As. Both commands ask first when [the PSD would lose something editable](#what-a-psd-save-asks-about). |
| Save As | [`DocumentActions.saveAs`](../../Sources/ChromaUI/App/DocumentActions.swift) offers Chroma Document, PSD Document and PSB Document to preserve layers. Use Export for flat JPEG or TIFF. `writeSnapshot` calls `DocumentIO.writeNative` directly for Chroma. PSD and PSB follow the layered export path to obtain a merged image as well as layer channels. |
| Export / Quick Export | [`ExportDialog`](../../Sources/ChromaUI/Dialogs/AppDialogs.swift) and [`DocumentActions.quickExport`](../../Sources/ChromaUI/App/DocumentActions.swift) take snapshots at different boundaries. The dialog captures `session.document` inside `afterPendingToolEdits`. Quick Export ends pending edits and captures `committedDocument`. [`DocumentActions.exportDocument`](../../Sources/ChromaUI/App/DocumentActions.swift) routes CMYK to `DocumentIO.exportInks`, native export to `DocumentIO.exportNative`, and other formats through `Compositor.exportSource`. Export produces a copy without marking a history entry saved. |
| Artboards to Files | [`ArtboardExport`](../../Sources/ChromaUI/App/ArtboardExport.swift) writes each visible board intersecting the canvas as an independent PNG or JPEG. It shares the slice naming and replacement prompt. `Compositor.exportArtboard` composites only the board into its region, keeping document coordinates for effects and adjustments. |
| Export Slices | [`SliceExport.run`](../../Sources/ChromaUI/App/SliceExport.swift) ends pending edits, captures `committedDocument` and writes each user slice, in number order, as `<document>-<slice name or number>` PNG, JPEG, TIFF or AVIF. A deep crop runs on `LayerTreeStack` before the worker exports the cropped copy through `DocumentActions.exportDocument`, so `ExportFormat.unavailableReason` gates it (no native CMYK). |
| Print / Page Setup | [`DocumentPrinting`](../../Sources/ChromaUI/App/Printing/DocumentPrinting.swift) ends pending edits and prints `committedDocument` through the system print panel. See [Printing](#printing). |

For `UserDefaults` keys and the Start window’s Projects store, see [Interface](ui.md#persisted-user-state).

Open resolves links and the spelling on disk off the main thread before checking for an existing window.
Page-aware opens inspect the file before reusing a window. Each page and the layer stack share the file URL,
so reopening the same multipage file offers the choice again. Single-picture files still reuse their window.
If inspection fails because the file moved or became unreadable, an open session can still show its window.
With no matching session the error reaches the caller.
The window keeps that resolved path, so redirecting a link later cannot change which document Save replaces.
A window whose file was moved or renamed is found by the file itself and takes the new name.
The reader also reports whether the source can be saved in place. Imported pages and mismatched
file types keep their URL for reopening but require Save As until a new file has been saved successfully.
A queued save uses the same destination for ordering and writing, including a second Save during Save As.

### Multipage pictures

[`RasterPages`](../../Sources/ChromaIO/RasterPages.swift) inventories TIFF pages, GIF, APNG and WebP frames,
and HEIF or AVIF pictures from directory and decoder metadata. TIFF skips reduced-resolution IFDs and masks,
bounds directory traversal and rejects cycles. ImageIO supplies the display images for HEIF and AVIF.
Auxiliary data and thumbnails belong to those images. The primary picture is first in the picker.

TIFF's selected directory feeds the same exact-row, planar alpha, Lab, CMYK, ICC and orientation readers as
a standalone TIFF. Its ImageIO source addresses one directory over the original bytes. Animation decoding uses
ImageIO's composed frames, including blend and disposal. For an APNG with a separate poster, [`APNGFrames`](../../Sources/ChromaIO/APNGFrames.swift)
presents the poster as an initial frame that clears the canvas. The picker exposes the real animation frames.
[`APNGExact16`](../../Sources/ChromaIO/APNGExact16.swift) composes exact-row 16-bit patches in straight
device codes and composes their thumbnails at display size. Each `RasterPages.Thumbnails` actor
keeps one preview size. The canvas advances after disposal, with checkpoints for backward seeks.
The canvas and checkpoints share a 4 MiB bitmap budget (`APNGExact16.thumbnailCacheByteLimit`).
Changing size replaces them and closing the chooser releases them. Cancellation before drawing
leaves the patch for the next request.

Open All as Layers checks a memory estimate for the stored layers and decode scratch before loading any of them.
It uses the first picture's precision and color settings, with the same conversion as Place for other pictures.
For TIFF, the estimate checks all channels of the first page's BitsPerSample and SampleFormat fields.
Floating-point or uncertain sample layouts use the Float32 storage cost. Opening a single page skips this stack check.
The canvas uses the largest width and height in the set. All layers start at the canvas origin, with the first
on top and visible. This stack is the session's initial history entry. Place and file drops use the first
picture, and raster exports write one picture.

### Paste, Place and clipboard precision

[EditorSession+ImageTransfer](../../Sources/ChromaUI/Session/EditorSession+ImageTransfer.swift)
checks the pasteboard revision around the read and uses the [document conversion worker](editing.md#pending-state-and-the-command-boundary).
A multi-file drop inserts one layer per file in one history step. Cancel and Undo can discard a pending transfer.

[`DocumentIO.directWorkingRaster`](../../Sources/ChromaIO/DocumentIO+Exact16.swift) accepts a document with one
visible Normal RGB or Grayscale pixel layer at full opacity and fill, without clipping, a mask or effects.
[`RasterContent.transferring`](../../Sources/ChromaCore/Pixels/Exact16ColorConversion.swift) skips color conversion
when ICC digests match and shares the surface only when the storage format also matches. A conversion out of
straight UInt16 drops the source plane’s declared extent, which only exact storage can persist. Other RGB-backed sources
composite in associated Float32 bands through [`CompositeBandSource.rasterizingTransfer`](../../Sources/ChromaCore/Export/CompositeRasterTransfer.swift).
PrismColor converts straight samples using Color Settings intent and black point compensation. Owned conversions
to linear RGB Float32 store the unbounded pre-shaper result. Integer storage clamps and rounds at the boundary.
Straight samples can retain hidden color, which association clears.

Paste and Place use the [reader's assumed profile](#flat-formats-and-memory-use) for untagged input.
Native CMYK input, including JPEG, uses the ink ICC for a proof into RGB, Grayscale or Lab. Paste and Place in CMYK
separate additive images using the same ICC conversion as Open followed by Convert Mode. Between CMYK
profiles the transfer uses the Color Settings intent and black point compensation and reports profile
conversion once. Matching ICC bytes keep the plate codes, rescaling only when the channel depth differs.
`DocumentIO.readForPlacement` and `RasterIO.readTransferImage` use
[`LabImageTransfer`](../../Sources/ChromaIO/LabImageTransfer.swift) for Lab placement and external Lab TIFF Paste.
Placement checks the padded Float32 tile cost before staging a compressed PSD composite or converting samples.
It converts D50 samples from merged PSD/PSB planes or an ImageIO Lab TIFF provider directly to the destination
profile in associated Float32 and reverses ImageIO's CIELab chroma bias for photometric 8.
[Lab TIFF Open](#lab-interchange) stores integer carrier codes.

Copy publishes a tagged PNG. Paste prefers the private CMYK image, then the private Float32 image, PNG
and TIFF. If the private Float32 image cannot be decoded, Paste tries the accompanying PNG and TIFF. [The CMYK clipboard codec](../../Sources/ChromaIO/DocumentIO+InkClipboard.swift) stores a versioned
header, the original ICC bytes and sparse native tiles with separate coverage at source depth. It validates
dimensions, section lengths and tile coordinates before allocating the tiles. The accompanying PNG is a
tagged sRGB proof. CMYK Copy and Cut encode on the transfer worker. Cut commits only after the clipboard
write succeeds.
`DocumentIO.encodeExact16Clipboard` writes a marked UInt16 PNG for RGB or managed Gray. The PNG retains straight
words and compresses bounded row bands in parallel when large enough. `decodeExact16Clipboard` uses `Exact16PNG`.
Unmarked RGB or Gray input can keep associated provider samples in Float32 through `RasterIO.readTransferImage`
until storage in the destination format. `EditorSession.copyFloat32` publishes a clipped PNG tagged with
the RGB working profile alongside the private Float32 image. [`DocumentIO.encodeFloat32Clipboard`](../../Sources/ChromaIO/DocumentIO+Float32Clipboard.swift)
writes the lossless one-layer native image to memory with an empty preview chunk. It carries RGB or
Grayscale mode and the exact working ICC. Copy, Cut and Copy Merged preserve extended samples and
Float32 coverage, including selection weighting and layer placement. A matching Gray carrier keeps the
samples on Paste. Transfers between modes follow Place's profile conversion and destination mode projection.

## Photo metadata

[PhotoMetadataIO](../../Sources/ChromaIO/PhotoMetadataIO.swift) reads EXIF, IPTC, TIFF, GPS and XMP through
the raster decoder's ImageIO source. Direct 16-bit PNG and TIFF imports open a metadata-only source.
The document carries a copy-on-write UTF-8 XMP packet of at most 256 KiB. Malformed and oversized packets
are omitted on import. The packet excludes orientation, sample dimensions and layout,
resolution, color-profile tags, thumbnails and opaque maker notes. The pixel and ICC paths supply the
output orientation, size, resolution and color description.

Saving a Chroma or PSD document keeps the packet, including location. Chroma stores it in the optional
`photoMetadata` manifest field, which changes neither the version nor the features: a reader without the
field opens the document and leaves the packet behind. PSD and PSB use image resource 1060 (XMP). Standalone EXIF and IPTC PSD
resources have separate binary layouts and are outside this mapping. Standalone EXIF, populated IPTC
and copyright fields require Save As even with XMP, because the packet can contain different information.
Embedded previews, layer selections and print settings also require a copy. The writer cannot safely reuse
a preview of earlier pixels or a selection that refers to the original layer tree. Oversized or unimportable PSD XMP requires
Save As unless the packet fits the limit and its XML contains only document, instance or version IDs.

Export offers All, Copyright and contact only, or None. GPS and structured location fields require an
explicit opt-in for each Export dialog. Quick Export, slices and artboards use the remembered metadata
selection with location off. Copy, Paste, Place and layer/path dragging exchange image or layer data
without applying photo metadata to the destination.

JPEG, HEIC, AVIF, ordinary PNG, GIF and platform-encodable WebP use ImageIO for descriptive tags. The
direct PNG writer stores the packet in an XMP iTXt chunk. TIFF stores it in tag 700, including exact
16-bit, CMYK and Lab. These writers leave the sample stream and ICC payload independent of the packet.
BMP and Radiance have no standard photo metadata fields. OpenEXR has individual header attributes and
no standard field for the full EXIF, IPTC and XMP packet.

## Native `.chroma` container

[`NativeDocument.write`](../../Sources/ChromaIO/NativeDocument.swift) writes a single file. In byte order it contains a 36-byte
big-endian header, chunk payloads, a UTF-8 JSON manifest and a directory with a 24-byte entry per chunk.
The header starts with `CHROMA\r\n`, then major/minor, manifest offset and length, chunk count and preview
chunk index. The writer reserves header space and patches it after writing the payloads and directory.
Layer restoration uses the manifest and tiles. [`NativePreview.png`](../../Sources/ChromaIO/NativePreview.swift)
writes a tagged SDR Display P3 PNG up to 256 pixels on its longest side using built-in conversion settings.
It proofs merged native inks through `InkColorTransform`, downsamples a supplied size-matched composite or samples
`CPUComposite`. Only a supplied composite for an RGBA32F document uses the extended resampling space. Owned
Float32 conversions evaluate linear Display P3 before clipping for SDR.

| Version emitted | First matching condition in [`NativeDocument.write`](../../Sources/ChromaIO/NativeDocument.swift) |
| --- | --- |
| 1.9 | A 32-bit RGB or Grayscale document with a word layer mask declares `deep-document-word-masks` with base version 8. Cubic shape layers declare `cubic-shapes`. Text layers with character overrides declare `text-runs`, and those with caps, letter scale or paragraph spacing `text-caps-scale-spacing`. |
| 1.8 | A 16-bit document contains a word layer mask. Each word mask uses `wordBuffer` in place of `buffer`, with little-endian UInt16 data in the existing gray bands. Byte masks and selections retain their existing fields. |
| 1.7 | A 16-bit RGB, Grayscale or Lab document declares or contains an exact UInt16 raster, including a cached text or shape raster. The manifest carries the RGB or Gray ICC and any declared raster extents, including the retained plane of a destructively cropped vector cache. |
| 1.6 | Managed Grayscale uses a Gray `workingICC`. |
| 1.5 | RGB with any working profile, another non-ink mode with a custom RGB profile, or 32-bit Grayscale with an assumed or intentionally untagged RGB profile, including named spaces. `workingICC` stores the bytes, origin and optional intentionally untagged flag. |
| 1.4 | Native CMYK carries its `inkICC`, origin, optional `inkIntentionallyUntagged`, swatches and process rasters. Optional `prefersExactInkProof` preserves the direct-proof preference for conversion to RGB or Grayscale. |
| 1.3 | The extended legacy layout records mode, depth and pixel aspect for modes using a legacy RGB space, such as 32-bit Grayscale, Bitmap and Lab. |

For app saves and exports with masked effects, the embedded PNG samples the Metal composite in working
codes before preview color conversion. The preview is at most 256 pixels on a side.
The native writer validates path identity, geometry and tile positions before file replacement.
[LayerTreeStack](../../Sources/ChromaCore/Model/LayerTreeStack.swift) reserves stack space for deep render
and encoding passes and for native decoding, where the depth is unknown. Deep CPU previews sample their
rows on that same stack. Each group adds four JSON containers. Save As, the PSD warning and the
native writer use `DocumentIO.nativeGroupDepthReason` to leave room for the layer payload within
the codec's 512 containers. A populated raster fits inside 125 nested groups and a cubic shape
inside 124 because its anchors require extra nesting. The PSD warning reserves space for pixels.
Native saves still accept compact leaves such as solid colors inside 126 groups and a final empty
group at 127. Save As explains the limit and disables Chroma Document
for deeper trees. If that was the initial choice, the panel selects PSB and the usual loss warnings apply.

The editor and native writer use `GrayBuffer.maximumMaskBytes` to limit each dense selection and
pixel mask to 1 GiB. A word mask uses two bytes per sample. The writer checks the stored depth after
compacting eligible 32-bit document masks. An oversized plane stops the save before replacement
and the error identifies the selection or the layer carrying the mask.

The writer’s extended-format predicate is separate from validity. [`Manifest.document`](../../Sources/ChromaIO/NativeDocument.swift)
rejects an unsupported mode/depth or a document pixel format inconsistent with the declared depth.
Each RGB raster records its own format, so a valid document can include mixed layer storage.
[`StoredLayer.Content`](../../Sources/ChromaIO/NativeDocument.swift) stores text and shape parameters alongside their rendered rasters,
group children and expansion, adjustment and fill content, and separate RGB and ink raster alternatives.
Black & White stores its optional disabled swatch in `inactiveTint`. Only `tint` affects pixels.
Hue/Saturation stores its named range records under the optional `ranges` key. Each record holds three
shifts and four boundary angles in degrees. Master-only settings omit the key.
The default Reds boundaries are 315°, 345°, 15° and 45°. Each following range advances them by
60° around the circle. PSD import maps zero-shift records with Chroma 1.0.0's placeholder angles
to the standard defaults.
The manifest stores selection coverage, active and selected layer IDs, guides and global light. `Manifest` omits
`colorSamplers` and `slices` when empty. The reader drops samplers off the canvas or past
`ColorSampler.limit` and clips slices to the canvas (`Document.validateAnnotations`).
`Manifest` also stores the Work Path (`workPath`), saved paths (`paths`) and the active path's UUID
(`activePathID`) as optional fields in each existing container version. A missing field means no Work Path,
no saved paths or no active path respectively. A vector mask chosen in Paths is not stored as the active path.
A UUID without a matching path is cleared. The reader rejects duplicate path IDs and nonfinite coordinates.
Finite coordinates outside the canvas are retained.

Version 1.9 declares a `features` list and a `baseVersion` for the existing storage layout (2–8).
The reader rejects unknown feature names before decoding layer content and applies the base version's
ICC, tile and mask checks. The reader requires `deep-document-word-masks` exactly when a 32-bit
document stores a word mask. Grayscale at this depth keeps its RGB working profile. The writer uses
byte storage for each such mask whose coverage codes are all multiples of 257. Outside coverage is
always a byte. Cubic shapes use the `cubicPath` kind and require `cubic-shapes`, even in nested
groups. Each outline is limited to 65,536 subpaths and 65,536 total anchors. Its coordinates and handles
must be finite with magnitude at most one billion document pixels. Text overrides use the optional
`runs` key. The reader requires `text-runs` for that key and rejects ranges outside the string, ranges that
split surrogate pairs, noncanonical lists, and invalid or unbounded attribute values. A run's `caps`, `horizontalScale`
and `verticalScale` and a text's `spaceBefore` and `spaceAfter` require `text-caps-scale-spacing`. The scales are 0.01 to
10, and the spaces are omitted when zero. A layer’s optional `vectorMask`
requires `vector-masks`. Its path uses the cubic outline limits and the loader checks its affine or
projective mapping. A cached PSD shape with a transparent gradient keeps its outline in `effectShapeMask`
for layer effects without clipping cached pixels twice; that optional field requires `effect-shape-masks`. A pixel or vector mask with nondefault `density` or `feather` requires
`mask-adjustments`. These optional fields are omitted at 100% and 0 px, leaving files that
use the default settings in their normal base version and byte layout. A pixel mask that repeats the
edge of an imported canvas for feathering stores its size in `featherCanvas` and declares `mask-feather-edges`.
Without that field, the feather uses the mask's outside code at every edge. Layer effect clipping uses optional
`layerMaskHidesEffects` and `vectorMaskHidesEffects` fields and requires `mask-effect-clipping` when stored.
The writer omits false values. Missing fields decode as false. A layer whose [Fill](rendering.md#fill) isn't plain opacity
declares `content-fill`. In a file without that declaration, Fill on such a layer means opacity, so the reader multiplies it
into the layer's Opacity and sets Fill to 100%, which draws the layer as the file's author saw it. CMYK documents multiply Fill
into Opacity and never declare it. A layer's optional
`knockout`, `shallow` or `deep`, requires `knockout` and is omitted when there is none. A layer whose [blending groups](rendering.md#blending-groups) aren't the
default stores `blendsClippedLayersAsGroup` as false or `blendsInteriorEffectsAsGroup` as true, and either one requires
`blending-groups`. A layer whose [transparency does not shape it](rendering.md#blending-groups) stores `transparencyShapesLayer` as
false and requires `transparency-shape`. Both the field and the feature are omitted at the default of true.
Gradient Fill layers require `gradient-fills`. The loader validates stop positions,
midpoints, alpha, finite colors, angle, scale and center offset. A fill or layer effect with a nondefault
gradient interpolation method or nonzero smoothness requires `gradient-interpolation`. Absent fields
select component interpolation and zero smoothness. Pattern Fill layers require `pattern-fills`
and reference a shared `patterns` table. Layer styles with Pattern Overlay require `pattern-overlays`
and reference the same table. The style stores the effect switch, blend mode, opacity and placement
separately from the shared tile. Each tile stores its RGBA8 plane and any exact UInt16 or associated
Float32 plane in separately sized chunks. The loader checks dimensions, plane lengths, finite Float32 samples
and affine placement. Operations, even-odd components and
initial fill overrides on document paths, cubic shapes and vector masks require `path-operations`.
An empty vector or effect shape mask with an explicit zero fill also declares `empty-mask-coverage`.
Without that feature an empty mask reveals the layer, including when the last contour left a starting
plane behind.
Boolean document paths use the same limits as cubic outlines. Shapes created from initially filled paths
store the local canvas in `initialPathFillBounds`. Documents with no declared features use the corresponding
base version and omit the feature fields. PSD exports editable text through its rendered layer pixels. Vector
clipping uses a pixel mask combined with any enabled pixel mask, except for representable vector masks on
editable solid, Gradient Fill and Pattern Fill layers or layers carrying styles or live mask settings.
When either mask is disabled, the writer keeps the vector path separate wherever PSD can store it.
PSD and PSB store independent effect clipping in the one-byte `lmgm` and `vmgm` blocks, with absence
or zero meaning the mask shapes effects and one meaning it clips the finished result. The writer emits
`vmgm` even at zero for an editable vector mask so the reader uses its path on an unstyled layer.

[`NativeDocument.read`](../../Sources/ChromaIO/NativeDocument.swift) accepts 1.0 through 1.9. Versions 1.0 and 1.1
use raw or LZFSE chunks, half-float rasters and single-chunk masks. Versions 1.2–1.8 use tagged tile formats and
banded masks. Missing fields default to RGBA16F storage, RGB mode, the stored format's depth, square aspect and
default global light. An empty saved tree stays empty.

Non-ink 1.5–1.8 manifests store `workingICC` in place of the legacy `colorProfile` name, and the reader requires it,
except that a 1.8 Lab manifest can carry the name instead. `Manifest.document`
requires a Gray ICC for 1.6 and for Grayscale in 1.7–1.8. For 8- and 16-bit Grayscale with a legacy RGB profile,
`WorkingColorProfile.legacyGray` samples its neutral response to derive an assumed Gray profile. Native ink
manifests use `colorProfile` alongside `inkICC`. An absent ink origin defaults to embedded.

[`NativeChunks.Reader`](../../Sources/ChromaIO/NativeChunks.swift) checks directory extents, flags, expanded sizes and references
before constructing tiles. [`StoredRaster`](../../Sources/ChromaIO/NativeDocument.swift) checks offset/coordinate arithmetic and
rejects duplicate coordinates. [`StoredInks`](../../Sources/ChromaIO/NativeDocument.swift) checks coordinates and native plane sizes
with the chunk reader. The reader requires the ink ICC for minor 4, admits it in 1.8 for native-ink documents, validates the profile and
ink stack, and rejects unprofiled CMYK or ink content in an incompatible layout.

[`NativeTileCodec.Codec`](../../Sources/ChromaIO/NativeTileCodec.swift) assigns raw 0, LZFSE 1, uniform 2, predicted LZ4 3,
predicted LZFSE 4, LZ4 5, straight UInt16 predictor plus LZFSE 6 and the UInt16 half-guide codec 7.
A uniform RGBA tile stores one pixel. Nonuniform RGBA8 and RGBA16F use
reversible, format-specific predictors with raw fallback. RGBA32F uses LZ4 or raw bytes.
[`NativeChunks.Writer`](../../Sources/ChromaIO/NativeChunks.swift) shares chunk references for shared tile storage and bounds parallel
codec batches. Gray bands use uniform, LZ4 or raw. Native ink chunks carry both planes as LZ4 or raw.
[`NativeChunks.Entry`](../../Sources/ChromaIO/NativeChunks.swift) uses format tags 0 (untyped), 1 (RGBA8), 2 (RGBA16F),
3 (RGBA32F) and 4 (RGBA16U). Tag 4 begins in 1.7 and permits raw, uniform or either UInt16 codec. Codec 6 decorrelates the
RGB channels from green (R−G, G, B−G, A), differences each row against its left neighbor starting at zero,
and splits each channel into high and low byte planes before LZFSE. Calculations wrap modulo 65536.
Codec 7 prefixes a big-endian UInt32 stream length, encodes a premultiplied binary16 guide using
`HalfTilePredictor` and LZFSE, then encodes a full tile of wrapping UInt16 residuals with LZ4.
`UInt16HalfGuide` reconstructs four words from each half guide pixel, by unassociating RGB at Float32
precision and rounding to 0…65535, and adds the residuals modulo 65536. A zero-alpha guide predicts
four zero words. `HalfTilePredictor.decode` restores guide samples into scratch before the residuals are applied.
The encoder selects this path when a sample of covered pixels matches the guide
closely enough and the residual stream is small. This lets data quantized by half float retain that
compression structure without losing exact UInt16 codes.
Chunks that would expand under compression are stored raw. The reader checks format, codec and expanded
length in the directory and checks each raster reference against its declared format. In 16-bit RGB and
Grayscale documents, it restores shared tile chunks directly into straight UInt16 storage where needed,
including hidden layers and vector caches. Half-float samples are unassociated before rounding, with
zero color where the source alpha is zero. Byte layer-mask bands widen by 257 as they decode. Exact
tiles keep their samples and word-mask bands decode directly into the word plane. Selections keep their byte representation.

[`FileIO.atomically`](../../Sources/ChromaIO/BinaryIO.swift) creates a temporary sibling, writes, synchronizes and closes it, then
renames it over the destination. Keep any operation that can fail during encoding inside this transaction
so a failed save preserves the previous file. The cleanup path removes the temporary file, and a later save in the same
folder removes one that a crash left there a day or more ago. The replaced file's tags and other extended attributes,
access list, owner, group, permissions and creation date go to the new file just before the rename. They are copied again if
the old file's change time shows a later edit right before the rename. A change after that last look is lost.
The access list is applied in full and checked again after setting permissions, including inherited entries.
A file without a list stays without one, even in a folder that passes its own list to new files.
macOS lets few accounts assign another owner or a group they don't belong to. The save then keeps
whichever of the two it can. When the group changes, the group and everyone else keep only the permissions they
both had, and a list with an entry for the owning group stops the save.
`DocumentIO.replacementPolicy` is asked once, right before the new file takes its place. It names what may be there: the
approved file, replaced by an atomic `rename`, or nothing, and then `RENAME_EXCL` keeps the name from being taken meanwhile
where the volume supports it. Anything else throws `IOError.destinationChanged`. What another program writes between
that check and the rename is lost.
If any other part of the transfer fails, the original stays in place and the save reports an error. An explicitly chosen
symbolic link resolves to its target. A hard link to the old file keeps the old contents.

Each document and image encoder passes its format to the atomic writer. `ExportFormat.validateDestination`
checks the resolved filename before replacement. Linked and panel-selected outputs require a compatible
extension, including aliases such as JPG and JPEG. A direct PSD write cannot follow a link that switches
between PSD and PSB because the supplied filename already determined the container version.
Save As checks before asking about PSD losses, so an invalid destination cannot record consent.

`DocumentIO.withFixedDestinations` protects resolved saves, exports and generated slice and artboard names.
It rejects links and other nonregular destinations before the batch starts. Both batches check output sizes
before replacing any files, including the scaled JPEG and 16-bit PNG limits. Artboards use the portion
inside the canvas. Slices also check the crop dimensions and classic TIFF size limits. A refused crop
can return the entire canvas, and a late refusal can leave earlier files replaced. The synchronous writers
use the bound paths directly and reject links, including dangling links, when transferring metadata.
If a link replaces an open document’s resolved entry or its containing folder, Save fails and the edits
stay unsaved.
The first successful rename in each output folder schedules a background scan for abandoned saves.
Nested writes share the batch’s cleanup schedule. A later batch can scan the same folder again.

`StoredLayer.artboard` in `NativeDocument.swift` optionally stores a root group's rectangle and background. Its name and
children use the ordinary layer fields. A missing artboard field restores a regular group. The reader rejects
invalid geometry or nesting. Both the reader and writer require unique layer IDs across the tree,
including hidden groups, because editing and rendering index all layers by ID.

The manifest has no checksum, so the reader checks every number that later code does arithmetic with. A canvas or mask
position out of range fails the open. The writer applies the same limits to canvas sizes and layer mask origins
before replacing the file. Layer opacity, Fill and mask density are limited to 0…1. A slice out of range, a selection of another canvas size and an unusable
resolution are left out, because the artwork is intact without them.

### Adjustment formulas

A document declares `adjustment-formulas` when the look of an adjustment depends on the formula and the layer uses the current
one, `Adjustment.dependsOnFormula`. Those are:

- Vibrance with positive Vibrance or nonzero Saturation
- Hue/Saturation with a Lightness other than 0 or a positive Saturation in Master or a range, and Colorize off
- Hue/Saturation with Colorize on, unless Lightness is −100 or 100
- Brightness/Contrast with either amount set and Use Legacy off
- Selective Color with Black and another ink set in the same color range

In a file without the declaration the reader sets `usesEarlierFormula` on such layers, so they look as they did when the file
was saved. The writer stores that as `earlierFormula` with the settings, except for Vibrance. Vibrance instead
stores `linearLight` for the current formula. A missing key keeps HSL even if a different adjustment needed
the declaration. Colorize writes `earlierFormula` explicitly for both formulas. A missing key keeps
luma for Colorize even alongside a layer that uses the current formula.
PSD has no place for the earlier formula, so `psdSaveLosses` lists it.
Save therefore asks before it writes over a [PSD or PSB without Version Info](#psd-and-psb-fidelity) that has such a layer.
Reset replaces the settings with defaults that use the current formula. Undo brings the earlier one back with the settings.

Hue/Saturation stores the active sliders in the original fields. Optional `inactiveValues` holds the other
set in hue, saturation, lightness order. Switching Colorize exchanges the sets, leaving all six ranges intact.
When the other set is absent, the first switch starts from the current sliders. The optional field
`psdRangeData` keeps a 36-byte extension that can follow the six ranges in `hue2`. Other unrecognized
non-padding bytes there require Save As.

### Layer effects and fills

The optional `usesCoverageDrawing` field selects fractional Stroke and Spread boundaries and triangular
shadow and softer glow filters. It also selects pixel-aligned axes on nonlinear Gradient Fills,
Gradient Overlays and gradient Strokes, and draws effects
[on the composite](rendering.md#effects-on-the-composite). Styles and fills that look different because of it require
`layer-effect-drawing` in the 1.9 feature list, so a Normal layer with a Color Overlay doesn't. The settings of an enabled effect
decide, not whether it shows: an overlay at 0% opacity on a Multiply layer counts, because an earlier version would draw it the old
way once its opacity is raised. A missing field preserves the
binary silhouette, Gaussian blur, continuous axes, layer-sized stroke gradient and an appearance blended with the layer's
mode. If the file doesn't declare it, the reader removes the field where only the blending needs the declaration, and refuses the
file where a shape does.

Linear Gradient Fills and Gradient Overlays imported from other PSD writers carry `usesPixelLine`
and require the same feature. This keeps [the two pixel endpoints](rendering.md#gradient-fill-layers)
when saved with native gradients, which omit the field and span the projected frame. On a PSD round
trip, `PSDEffects` preserves the choice with `chromaPixelLine` on the imported gradients. Only a
recognized Chroma writer can select the native projection.

Pattern Fill and Pattern Overlay placements carry the optional `usesPixelGrid` field, which places scaled and
turned tiles on whole pixels. A placement that draws differently for it requires the same feature. A missing
field keeps smooth sampling at pixel centers.

Layer ▸ Update Effects and Fills sets both fields throughout the document in one undo step, including on
hidden and locked layers. `Document.updateEffectsAndFills()` checks the fields even where the two drawings
look alike. Gradient Overlay and gradient Stroke share the style's field. To keep Angle gradients turning
the same way, the command toggles Reverse on an overlay and reverses the stops and segment midpoints on a
stroke. A Gradient Fill keeps `reflectedAngle` and `reverse`. `PSDEffects.writeGradientFill` accounts for the
axis when it writes them. Adjustment formulas are independent.

### Compatibility names and numbers

Keep existing wire values when adding a case. Old manifests, projects, templates, preferences, shaders
and PSD mappings each have consumers outside the code being edited.

| Contract | Values or mapping to preserve |
| --- | --- |
| [`BlendMode`](../../Sources/ChromaCore/Blending/BlendMode.swift) | Native `StoredLayer` encodes the Codable enum with its string raw value. Preserve those names and the distinct `shaderIndex` mapping used by Metal and [`PSDStructure.key`](../../Sources/ChromaIO/PSDStructure.swift) for PSD’s four-character keys. |
| [`ColorMode`](../../Sources/ChromaCore/Model/ColorMode.swift) and `BitDepth` | The names are bitmap, grayscale, rgb, cmyk and lab. The depth codes are 1, 8, 16 and 32. |
| [`PixelFormat`](../../Sources/ChromaCore/Pixels/TileStorage.swift), [`CMYKFormat`](../../Sources/ChromaCore/CMYK/CMYKTile.swift) | Preserve rgba8, rgba16f, rgba16u, rgba32f, cmyk8 and cmyk16. The binary directory tags and codec numbers above have separate mappings. |
| [`ColorProfile`](../../Sources/ChromaCore/Foundation/Color.swift) and [`CMYKProfile.Origin`](../../Sources/ChromaCore/CMYK/CMYKProfile.swift) | Preserve the legacy strings sRGB, displayP3 and adobeRGB and the origins embedded, assigned and assumed. |
| [`LayerLocks`](../../Sources/ChromaCore/Model/Layer.swift) | Transparency, pixels and position use bits 0, 1 and 2. [`PSDWriter.record`](../../Sources/ChromaIO/PSDWriter.swift) emits these bits or the original Lock All word described below. |
| [`LengthUnit`](../../Sources/ChromaUI/Components/Units.swift) and `ResolutionUnit` | Unit identifiers include pixels, percent, inches, centimeters, millimeters, points and picas. Resolution identifiers are pixelsPerInch and pixelsPerCentimeter. Display labels can be localized independently. |

## PSD and PSB fidelity

For RGB and managed 8- or 16-bit Grayscale, [`PSDReader.Resources`](../../Sources/ChromaIO/PSDReader.swift)
reads exact ICC bytes from resource 1039 and the intentionally untagged flag from 1041 independently.
`PSDReader.read` attaches the profile to the decoded samples.
`readForEditing` also tracks source data the document cannot represent. A negative layer count or an
explicit transparency tag identifies merged alpha. Otherwise the first ID in resource 1053 identifies
opacity (zero) or a saved channel (nonzero), even with a localized name. Conflicting lists favor opacity.
Without an ID, a first channel name (1045 or 1006) other than `Transparency` identifies a saved channel.
Display settings alone leave the first extra plane as opacity in a flat RGB, Gray or Lab image.
Unmarked extra planes, additional layer channels and
skipped layer descriptors require Save As so an ordinary Save cannot silently discard them.
Black & White keeps an RGB `tintColor` even when `useTint` is off. An unreadable enabled tint prevents
import of the adjustment. An unreadable disabled swatch keeps the channel mix and requires Save As.
Version 2 Photo Filter colors in D50 Lab
use signed hundredths for a and b. Import converts the swatch to the working profile and requires
Save As because the editable filter writes device RGB and cannot preserve the original Lab coordinates.
Levels and Curves map the Gray record to one shared transfer and write it in channel one. A lone master is
also readable. Conflicting Gray transfers, edited Lab channels and extra nonidentity channels require
Save As. The RGB adjustment model cannot apply them faithfully. The writer and save warning both
check the destination color mode.

Levels writes 62 sets in a 632-byte block with identity placeholders in reserved sets 28 and 29,
a version 3 `Lvls` extension and two padding bytes. The reader accepts arbitrary reserved values
and a shortened `ls` signature that counts an absent final set. A 292-byte block with identity
placeholders can carry Chroma RGB edits in Gray or Lab. When the document's channels cannot
represent these edits, the reader keeps all four transfers and requires Save As. An unreadable
extension also requires Save As and leaves the first four valid transfers editable.

Layer tags include any final zero byte in the declared length so a reader can advance by the length alone.
The reader also accepts older odd lengths with an external pad. Global tags align to four bytes outside the length.

The declared lengths of Exposure (16 bytes), Color Balance (20 bytes), Vibrance, Black & White and
modern Brightness/Contrast include the padding to a multiple of four bytes. The reader also accepts
the unpadded forms.

Version 1 Curves uses a 32-bit bitmap and four-byte payload
alignment. An empty bitmap represents identity, with or without an empty indexed copy. The short
16-bit mask is accepted only with all four complete RGB point lists. A shared curve in this layout
can save in place in Gray when all three individual curves are identity. In Lab, all four curves
must be identity to save in place.

[`PSDGradientMap`](../../Sources/ChromaIO/PSDGradientMap.swift) reads solid version 1 maps. Each
20-byte color stop includes a reserved word. Opacity is a 0–255 code in a 16-bit field. A dummy word
follows the 32-byte expansion before four-byte alignment. Short maps use 18-byte color stops, paired
percent opacities and a zero expansion body. Independent color and opacity positions or midpoints
require Save As because the editable gradient shares one set of stops.
The same rule applies when only part of a layer style can be read, including additional instances
of an effect or a pattern that cannot be resolved. Nonzero offsets on Gradient Overlay or Stroke,
nondefault stroke scale, reversal, alignment or dithering, unsupported glow paint and contours
outside the preset tables require Save As. Gaussian accepts the stored and legacy point lists
exactly and writes the stored list. Other presets require matching endpoints and point counts,
with up to two units of variation per interior coordinate. Corner flags rule out a preset match. Gray descriptor paint uses percent black ink. Its device gray code is one minus that fraction,
with no extra transfer curve. Solid fills, gradient stops, effects and monochrome tints
use this rule. Gray paint requires Save As because export replaces the original color space.
A gray solid vector shape prefers its existing cached pixels.
Normalized float RGB reads in unit coordinates. Unreadable or clipped colors require Save As.

`PSDStyleDescriptors` pairs coincident stops in order when combining color and opacity tracks.
In both tracks the PSD descriptor stores a midpoint on the ending stop of a segment. The model
uses the starting stop, so import shifts midpoints after sorting and export reverses the shift.
The unused first descriptor midpoint maps to the unused final model midpoint.
Independent tracks that split a nonlinear ramp require Save As. An omitted Gradient Fill angle
means zero degrees. The interpolation method uses `gs99` on Gradient Overlay and
`gradientsInterpolationMethod` on fills and strokes. `Intr` stores smoothness on a 0–4096 scale.
Effect modes accept short IDs and long names. An unknown mode requires Save As.
Effects, Gradient Fill, Pattern Fill and Pattern Overlay use the same writer recognition and Version Info check described below.
A recognized layer without Version Info retains the earlier drawing. When saving a copy,
the writer adds `chromaEarlierDrawing` only to styles, fills and pattern overlays that retain that drawing.
A recognized layer with Version Info uses the current drawing unless its descriptor has this flag.
Other writers’ records always use the current drawing.
A methodless 4096 ramp uses zero smoothness and starting-stop midpoints only with the writer's resource prefix, first terminated
Unicode layer name, empty blending ranges, terminated ramp name, ordered fields and paired RGB and opacity stops.
The writer marks imported smooth ramps with an explicit method to distinguish them from this layout.

Chroma writes unmasked gradient pixels and a separate vector mask. It reopens its own Smooth fills
with the editable ramp and mask. For other writers, an enabled Smooth fill uses cached pixels and
requires Save As if the combined ramp has fewer or more than two stops, its first midpoint differs
from 50% or its opacity varies. The raster
replaces the editable gradient in that case. Without a usable cache the fill retains the method
and draws an approximation, as effects do. A partially decoded fill without a vector mask also
prefers its raster, including unsupported methods, unreadable stops, gray paint and nonlinear
ramps with independent tracks. For padded or wrapped shapes, a nonzero or missing smoothness
or a non-Classic method requires two colors for live import. Linear fills must be axis-aligned
without dither. Radial, angle, reflected and diamond fills must be centered. Dithered diamonds
keep their raster because endpoint placement can differ. Other unsupported shapes keep cached
coverage and placement and require Save As.

Pattern Fill and Pattern Overlay use the layer's reference point (`fxrp`, x then y in document pixels)
plus the descriptor's `phase` when linked. An omitted `Algn` means linked. Unlinked patterns use only
the phase. Chroma keeps the pivot separately in the optional native field `psdReferencePoint`. Export
subtracts it from the document position of each linked pattern so opening a copy applies it only once.
The pivot follows the layer's geometry, including moves with an unlinked mask. A selected group's
pivot moves with its children but gives an empty group no bounds of its own. Warp moves only
pivots within the reachable part of its surface.

Photoshop also writes records on ordinary layers that hold nothing to lose, so these allow an in-place save: the layer
number, version, name source and change time. A color label and Transparency
Shapes Layer allow one at their default values.
[`PSDResourceLoss`](../../Sources/ChromaIO/PSDResourceLoss.swift) classifies skipped image resources and global blocks.
Layer links, layer comps, notes, animation and clipping path assignments require Save As. Empty lists, inactive
timelines and known settings allow Save. Unknown kinds and unreadable content require Save As. Keep this decision
at import because layer order, canvas positions and path names can change before the writer runs.
The window keeps the kinds of data left behind in `psdImportLosses`, separately from the document and undo history.
Save As names them in the panel. A save or export that would replace that source asks again, including when
the source was renamed. Saving a new copy clears the warning for that window. Pending saves and exports
keep the original warning with their snapshot until the write completes. A different destination never
gets the original's preview or unsupported records.
[`PSDResourceSaveTests`](../../Tests/ChromaIOTests/PSDResourceSaveTests.swift) checks both decisions.
The layer number, `lyid`, also places a layer's Dissolve speckles and gradient dither, `LayerID.patternSeed`, so they
stay where they are each time a file opens. `PSDStructure.layerNumbers` gives records without a number, or with one an
earlier record has, the lowest free one. It leaves out the top bit, in the reader and the writer alike, before it
compares them. The rest of a `LayerID` is random, so two open copies of a file never share IDs. The writer stores the
seed as the number. A `.chroma` layer whose seed is above the positive signed range loses the top bit there, and its
speckles move once, when that PSD is opened.
The reader and writer keep a layer's [knockout](rendering.md#knockout) in `knko`. A shallow one inside a group allows an in-place save.
One that reaches the Background, or that is combined with clipping, effects or an adjustment, requires Save As, because the
written file doesn't mark the Background and Chroma ignores the knockout of such layers or simplifies it.
A layer's [blending groups](rendering.md#blending-groups) are kept in `clbl` and `infx` and Transparency Shapes Layer in `tsly`.
The writer stores only a value that isn't the default. Any value but 0 or 1, padding that isn't zero, or a repeated record
with another value requires Save As, as for `knko`. The last record counts. In CMYK files, `clbl` at 0 requires Save As.
A `tsly` record or `infx` at 1 keeps the CMYK file from opening.

The high bit in `lspf` means Lock All. It sets all three local locks. The optional native field `psdLockAll`
holds the original word until someone removes a lock. The record's separate transparency flag also enables
that lock, and export sets the flag whenever transparency is locked. Artboard protection and unknown
protection bits require Save As.

The writer adds Version Info, image resource 1057, after the resolution and light resources that every Chroma PSD and PSB
starts with. A layer record is taken for Chroma's own when the file starts with those and the record has no blending ranges and a
terminated Unicode name as its first block. If such a file has no Version Info, it was drawn with Fill as opacity and the earlier
[adjustment formulas](#adjustment-formulas), so the reader calls `Layer.keepEarlierLook` once a layer has its group and artboard
settings. That moves Fill into Opacity and sets `usesEarlierFormula`, as in a `.chroma` file without the declarations. CMYK
documents keep their Fill. The layers of any other file are read as they are. [`ReleasedPSDTests`](../../Tests/ChromaIOTests/ReleasedPSDTests.swift)
checks all three kinds of file.

A pixel mask with bit 0 clear is linked. Its rectangle is in document coordinates regardless of linkage.
Chroma writes file version 2 in Version Info. A recognized Chroma layer with no Version Info or the original
Chroma version 1 record uses the opposite link bit. Only the older reverse group order also puts linked mask
rectangles in layer coordinates.

Absent ICC bytes use the [reader defaults](#flat-formats-and-memory-use). 32-bit Grayscale uses
an RGB carrier with three copies of the Gray ICC tone curve. `PSDFloatGray` writes that curve
back to a one-channel profile and preserves the untagged flag. A source profile that cannot
supply a usable Gray curve retains the legacy interpretation and requires Save As.
[`PSDWriter.makeResources`](../../Sources/ChromaIO/PSDWriter.swift) writes 1039 when profile embedding is enabled,
except for an assumed ICC on the exact 16-bit path or one that is both assumed and flagged untagged.
It writes 1041 whenever the flag is set, so both resources can coexist.

The reader skips short optional resolution, lighting, effect visibility and untagged resources. Layer and global
tagged blocks can omit their final padding. Up to three zero bytes after the layer info count as alignment
when no global mask length follows. A nonzero short remainder requires Save As. Each declared payload must
still fit inside its enclosing section.

ResolutionInfo (1005) stores two 16.16 densities and separate display units. `Document.resolution` uses
horizontal ppi, falling back to vertical. The optional `printResolution` preserves unequal axes and
nondefault units through PSD, PSB and native saves. Changing the shared resolution sets both axes to
the new density. Pixel aspect is independent.

[`PSDReader.Header`](../../Sources/ChromaIO/PSDReader.swift) reads both container versions. [`PSDWriter.write`](../../Sources/ChromaIO/PSDWriter.swift) selects PSB
only for a .psb destination. It checks a matching composite, dimensions up
to 300,000 per side and a representable signed layer-record count. PSD uses 32-bit section lengths
and limits of 30,000 pixels per side and 2 GiB per file. PSB uses 64-bit layer and channel lengths.
Save As finishes any submitted crop before checking dimensions. It disables PSD for an oversized
canvas and switches an initial PSD choice to PSB. Export checks the same limit before asking
for a filename. Channel writers check the PSD ceiling as they stream,
allowing for the shorter of ZIP and PackBits. `PSDMergedChannels` unlinks its temporary planes before
writing any samples, so the operating system releases them even if the process exits during a save.
A `PSDSizeLimit` cancels atomic replacement. Save and Export offer a new PSB panel through
[`PSBRetry`](../../Sources/ChromaUI/App/PSBRetry.swift). Accepting it queues the same snapshot and options
with a new destination, replacement record and claim. The panel records the file in its acceptance
callback. While the PSB question is open, `AppModel.psbQuestions` prevents a Close or Quit waiting on
the original write from closing the window or asking about the same edits. A Save chosen in Close
or Quit completes only when the person cancels or the retry ends. Once accepted, the PSB write
participates in ordinary Close and Quit waits. Tests lower `DocumentIO.psdByteLimit` per task.
[`PSDColorLayout`](../../Sources/ChromaIO/PSDColorLayout.swift) maps Bitmap, Gray, RGB, CMYK and Lab to mode IDs 0, 1, 3, 4 and 9
and uses the document depth, with an optional 8→16 export.
Float RGB and Grayscale carry a neutral 74-byte `hdrt` record in the color-mode section.
PSB appends the neutral version 6 `hdra` adjustment for a total of 112 bytes.
`PSDHDRToning` accepts an empty section and either known default preset, with or without
the corresponding adjustment data. Unrecognized settings require Save As.

[`PSDChannelWriter`](../../Sources/ChromaIO/PSDChannelWriter.swift) uses predicted ZIP for 16- and 32-bit layer color,
transparency and pixel-mask channels when the encoded channel fits within the raw or PackBits size.
Prediction restarts on each row. It differences big-endian words at 16 bits and shuffles bytes into four
planes before differencing the row at 32 bits. Parallel DEFLATE blocks are written in fixed row order
under one zlib header and combined Adler-32 checksum. Empty channels, 8-bit layers and the merged image
use the raw or PackBits layout. Lab layer conversion supplies both candidate encodings from each converted band.

[`PSDChannels.LayerRows`](../../Sources/ChromaIO/PSDChannels.swift) reads raw, PackBits, ZIP and predicted ZIP.
`PSDReader` reads layer channels in bands of whole tile rows, each about 64 MB of pixels or a single tile row
when that is larger. Contiguous masks use independent bands as small as one row.
It releases planar scratch after producing tiles or copying mask coverage. The ZIP inflater retains its state between bands and checks the zlib header, checksum,
exact expanded size and end of input. When a multi-plane ZIP composite supplies pixels, the reader stages
the decoded planes in a temporary file so it can read the corresponding rows from every plane in one band.

PSD and PSB store Density as a byte and Feather as a big-endian double in the layer mask
parameter fields. A real user channel (−3) places its flags, outside value and rectangle before
the parameters. Without that channel even a long parameter block belongs to the primary header.
The reader also recognizes a repeated primary header after the settings in legacy exports.
Unknown trailing mask data requires Save As. These settings apply separately to user and vector masks. `PSDMaskParameters`
maps PSD feather (Gaussian sigma) to twice that value in native radius units, except for
legacy repeated-header records which store native radius directly. PSD export divides by two.
A radius outside 0–1000 px is clamped and requires Save As. A feathered user mask that ends at a canvas edge
[repeats that edge](rendering.md#damage-and-reusable-pixels) for the blur. Chroma exports use the mask’s outside code unless the layer carries
the `chromaFeatherAtCanvas` flag in its `shmd` metadata, so each kind of mask keeps its appearance on reopening.
The flag survives a move away from the edge and a change to zero Feather.
The mask samples and outside code stay unchanged.

[`PSDStructure`](../../Sources/ChromaIO/PSDStructure.swift) sets group and raster limits for both the writer and the reader, so
a file that saves also opens. Change the limits there only.

- `checkLayerRaster` allows a layer 2²⁸ pixels at 8 bits and 2²⁷ at 16 and 32 bits, counting whole tiles
  at the edges of the layer’s own bounds. It also applies to the merged image
  when a file has no layer records, as in Bitmap documents, because the document then reopens from that image.
- `checkMask` allows a layer mask 2³⁰ pixels at every depth, with up to 64 MiB per decoded row.
- `maximumGroupDepth` allows 255 nested groups, excluding the document root. The writer uses a stack of
  pending group dividers to preserve layer order without a recursive call for each group.

A save past a limit stops before it writes and names what is too large.

### What a PSD save asks about

The same checks apply to PSB.

[`DocumentIO.psdSaveLosses`](../../Sources/ChromaIO/PSDSaveLoss.swift) lists the kinds of content a PSD flattens or
leaves out: text layers, shape layers, Pattern Fills and vector masks the writer renders, adjustments without a PSD
encoding or with an [earlier formula](#adjustment-formulas), effects that depend on a translucent solid color, document paths too far from the canvas to encode and the layers of a Bitmap document, including what a single
layer carries: a mask, effects, blending, hidden pixels or pixels past the canvas. It shares the writer's own checks for
pattern fills (`PSDPatterns.Writer.keepsEditable`), vector masks (`PSDWriter.vectorMaskBlock`), adjustments and document
paths (`PSDPathResources`).
`DocumentActions` shows [`PSDSaveWarning`](../../Sources/ChromaUI/App/PSDSaveWarning.swift) before Save or Save As writes
such a file, with the choice of a Chroma document, the PSD or neither. Converting a vector mask and merging
two enabled masks are distinct losses. Agreement covers each kind until the document closes
(`EditorSession.acceptedPSDLosses`), except when a path cannot be stored and the PSD would omit it, omit a vector
mask or overwrite a disabled pixel mask. A cached shape's separate effect outline also requires
approval because PSD and PSB saves discard it, which can change strokes and other effects.
Those losses require approval on every save.
`DocumentIO.writePSD` refuses a distant document path and names it. After approval `DocumentActions` takes those paths out
of the snapshot with `DocumentIO.withoutDistantPSDPaths`, so the `pths` names and active path still match and the open
document keeps every path. Paths with nonfinite coordinates are refused, never offered as an omission.
More than 8,000 layers and groups combined or more than ten nested groups can prevent other readers
from restoring the tree. Both warnings leave the hierarchy intact and are independent of the writer's
record and depth limits. Export asks only about those two limits, shares the session's answers and
leaves the document unsaved. It never removes distant paths to complete a copy. The alert offers a
Chroma document only when the group depth leaves room for layer content in the native manifest.
When the writer starts or stops keeping a kind of layer, update `psdSaveLosses` with it.

| Feature | What survives |
| --- | --- |
| Pixel layers, groups and masks | [`PSDWriter.record`](../../Sources/ChromaIO/PSDWriter.swift) writes positioned channels, names, group dividers, blend keys, visibility, clipping, opacity, fill opacity, supported locks, mask rectangle, default coverage and flags. PSD opacity is quantized to a byte. [`PSDReader.readLayers`](../../Sources/ChromaIO/PSDReader.swift) reconstructs the hierarchy. |
| Artboards | [`PSDArtboardDescriptor`](../../Sources/ChromaIO/PSDArtboardDescriptor.swift) writes an `artb` descriptor on each valid root board's opening group record. The reader also accepts `artd` and `abdd` there and restores the group as an isolated board with its blend mode. A board is never pass-through. Rectangle edges round to the nearest document pixel and may fall outside the canvas. White, black, transparent and opaque custom RGB backgrounds survive. Custom components are limited to the descriptor's RGB range. Invalid or nested artboards retain their group and children. The merged image includes the board backgrounds. |
| Adjustments and solid fills | [`PSDAdjustments.write`](../../Sources/ChromaIO/PSDAdjustments.swift) emits supported descriptors, including Levels, Curves, Exposure, Hue/Saturation, Invert and Posterize. Hue/Saturation's `hue2` block retains both Master and Colorize settings, plus the shifts and boundary angles for all six ranges as signed 16-bit integers. A solid fill gets a SoCo descriptor, which has no transparency. The writer multiplies it into Opacity, which weights the overlays, clipped layers and knockout like the color does. The other effects follow how opaque the shape is, so `psdSaveLosses` lists them unless their opacity is 0%. [`PSDWriter.appendRecords`](../../Sources/ChromaIO/PSDWriter.swift) omits adjustments for which the encoder returns no blocks, including Desaturate. Their appearance remains in the supplied merged composite. Reopening the layer tree cannot reproduce a missing adjustment. |
| Gradient Fill | `GdFl` stores the editable ramp, style, angle, scale, alignment, offset, reverse and dither. `PSDEffects` shares the descriptor fields with Gradient Overlay. `PSDWriter` streams cached pixel channels. An empty (0, 0, −1, 0) Gradient Fill cache with only compression words opens with Save As. Unsupported descriptors, including noise gradients, use cached channels when present. A supported nonzero-winding vector mask stays editable. Inverted or Boolean vector masks on import can use cached coverage. Projective Chroma vector masks export as pixel coverage. |
| Pattern Fill | `PtFl` references a pattern in a global `Patt`, `Pat2` or `Pat3` block. `PSDPatterns` resolves the pattern before reading the layer. Eight-bit indexed pattern resources expand their RGB triples and transparent index before sampling, for overlays too. The writer stores the colors but drops the palette, so these files need Save As. The writer uses this descriptor for editable 8-bit RGB or Grayscale fills. Writers also stream cached pixel channels. Missing or unreadable patterns use those channels. The descriptor holds the angle and scale. The writer decodes them again, and if they would draw other pixels than the fill, it adds the exact placement in the descriptor extension that Pattern Overlay uses. A turned fill on the pixel grid always has it, since its canvas turns are kept apart from its angle. Deeper pattern planes and geometry that needs a finite domain, reflection or nonuniform scale export through cached pixels. |
| Pattern Overlay | The `patternFill` effect in `lfx2` or `lmfx` references a global pattern through `Ptrn`. PSD stores it with single effects and PSB uses the multi-effect container. Group styles use `lfxs`. Pattern planes can carry byte, word or Float32 samples. An unreadable pattern skips its overlay and leaves the other effects intact. Chroma records the exact placement in a descriptor extension after canvas edits, and whenever the decoded standard angle and scale would draw other pixels. |
| Layer effects | [`PSDEffects.write`](../../Sources/ChromaIO/PSDEffects.swift) encodes the supported style model. Layers and groups use different effect tags. [`PSDReader.Record`](../../Sources/ChromaIO/PSDReader.swift) reads recognized modern or legacy effects and can skip unreadable effects. Unknown legacy effects, versions and blend modes require Save As when reading legacy effects. Effect lengths use document pixels. Physical lengths convert at the document resolution. The master percentage includes the print scale (ppi / 72), with 100% also accepted as neutral. The writer emits pixel lengths and the print scale. |
| Type and vector shapes | [`PSDWriter.appendRecords`](../../Sources/ChromaIO/PSDWriter.swift) exports their rendered raster channels. Editable Chroma text and path parameters live in the native format. Supported solid, gradient and pattern shapes keep their live fill and outline even with a bounded cache or a disabled stroke. Enabled strokes and unsupported fills use cached pixels without a second clip. Unreadable color or opacity stops require Save As even when a fill or effect remains editable. For padded paths and wrapped fills, the reader keeps the cache and requires Save As for missing stops, unsupported gradient interpolation, unknown or fractional linked pattern origins and fractional phases. Unpadded editable fills keep their descriptors. The writer limits fill channels to the enabled outline and its feather when outside coverage is zero. The sampler stays in document coordinates. If that cache is unreadable or absent, the reader can recover the path and any enabled, supported fill. A disabled fill stays transparent. Independent pixel-layer masks accept aligned or unpadded paths and fall back to generated coverage for unsupported outlines. |
| Bitmap | [`PSDColorLayout.storesAlpha`](../../Sources/ChromaIO/PSDColorLayout.swift) excludes layer records and alpha. The writer packs a single merged bilevel image and composites transparency over white. |
| Document paths | [`PSDPathResources`](../../Sources/ChromaIO/PSDPathResources.swift) reads and writes the Work Path (resource 1025) and saved paths (2000–2997). Open and closed subpaths retain linked or unlinked Bézier knots. Coordinates and handles, including those outside the canvas, are rounded to signed 8.24 fixed-point fractions of the canvas dimensions, which reach from −128 up to just under 128 times each side. Cropping keeps paths outside the canvas, so a narrow crop can put one [out of range](#what-a-psd-save-asks-about). A Pascal resource name has a 255-byte fallback and the `pths` document block carries the full Unicode name. Resource 1088 maps a Work Path or an unambiguously named saved path to the active path. Chroma assigns fresh path identities and retains component operations and fill rules. Clipping, symmetry and shape origination are outside document-path exchange. |
| User slices and color samplers | [`PSDAnnotationResources`](../../Sources/ChromaIO/PSDAnnotationResources.swift) writes version 6 of resource 1050 and reads versions 6, 7 and 8. User slice bounds, names and order survive. Empty automatic slices are discarded. Layer slices, web fields, clipped or unreadable slices and nonempty URL lists require Save As. Sampler positions and order use resource 1073 (version 3 on write, versions 1–3 on read). The reader also accepts legacy resource 1038 and ignores alpha-channel DisplayInfo (1077). Sampler readout settings are outside the document model. [`Document.validateAnnotations`](../../Sources/ChromaCore/Model/Annotations.swift) clips imported slices, drops off-canvas samplers and enforces the sampler limit. |
| Document guides | [`PSDGuideResource`](../../Sources/ChromaIO/PSDGuideResource.swift) reads and writes resource 1032. Guide positions round to the nearest signed 1/32 pixel, including positions outside the canvas. Non-finite positions and rounded values outside the representable range are omitted. The last valid resource supplies the guide list when the file contains duplicates. |
| Other document state | [`PSDWriter.makeResources`](../../Sources/ChromaIO/PSDWriter.swift) writes resolution, aspect, global light and applicable profile data. The native pixel selection and selected-layer set remain native-format fields. |

PSD/PSB length records carry the component operation after the knot count. The extended values are
−1 for continuation, 0 for Exclude, 1 for Combine, 2 for Subtract and 3 for Intersect. The next word
supplies even-odd (1) or nonzero winding (2). Unknown values use continuation and winding defaults
while retaining the contour. A conventional leading Combine in a single winding component is implicit.

The zero-filled legacy length record uses even-odd. Selector 8 specifies the initial fill with 0 for
empty and 1 for full coverage. With no contours, the writer keeps either explicit value as a separate
vector mask even on pixel and adjustment layers. With no valid flag, coverage is unknown. When contours are
present, a first Combine or Exclude starts empty and a first Subtract or Intersect starts full.
Chroma exports can carry explicit native starting planes. The reader recognizes their resolution
and light resources, first terminated layer name and final unpadded mask. Layer numbers and effects
flags are optional. An ambiguous leading continuation on a full foreign mask requires Save As.
Document paths retain their own initial fill. A shape fill with pixel alignment (`sn2P`) rounds its path’s origin
and size independently, keeping anchors and handles in proportion. These files still require Save As because Chroma stores only the aligned path.

When a Work Path, saved path, guide list, slice or sampler payload is unreadable,
[`PSDReader.Resources`](../../Sources/ChromaIO/PSDReader.swift) keeps the file open and requires Save As.
Duplicate saved path IDs, conflicting guide lists and sampler lists over the document limit also require
Save As. Invalid resource framing can prevent opening the file.

Managed Grayscale PSD artboard, solid-fill, gradient-fill and layer-style RGB descriptors use sRGB. The reader encodes them into gray
device codes, and the writer converts stored colors to sRGB for these descriptors. Raster planes carry gray
codes directly. Native `.chroma` files keep stored colors as written.

[`PSDReader.read`](../../Sources/ChromaIO/PSDReader.swift) restores layer records when present and checks only
merged compression framing through `validateComposite`. With an empty layer list it decodes the merged planes,
including the marked empty-tree case. For PSD descriptors with multiple drop shadows,
[`PSDEffects.read`](../../Sources/ChromaIO/PSDEffects.swift) reads the first into Chroma's single drop-shadow field.

### Integer PSD layer planes

Byte and word rasters retain the imported rectangle in surface coordinates. `PSDPixelRows.bounds`
expands it to include all nonzero straight samples, including hidden colors. Empty tiles stay sparse.
Only word rasters persist the rectangle in Chroma. Byte tiles retain hidden samples through a native
save, but an all-zero outer border can shrink on a subsequent PSD export.

`PSDReader.makeExactSurface` interleaves the decompressed RGB or Grayscale layer words. `PSDPixelRows.raster`
writes those words directly using the declared layer rectangle and any retained samples outside it.
Layered export retains offsets, color and alpha words, and supported masks.
PSD text and shapes with baked strokes use their pixel caches when available.

Mask planes preserve 16-bit coverage, outside coverage, and inversion, disable and linkage flags.
Byte mask planes widen by 257. A float mask rounds to the nearest UInt16 code and uses byte storage
when every code is a multiple of 257. `PSDWriter.write` requires 16- or 32-bit output for word masks. Additional PSD
image and layer channels have no editable slot. In a merged-only document, a saved channel never supplies coverage. Marked merged RGB and Gray transparency reverses PSD's white matte at UInt16 precision, with
loss of hidden color and possible quantization of straight samples. Lab and CMYK carry coverage separately.

### 16-bit flat files

[`RasterIO.exactRows`](../../Sources/ChromaIO/RasterIO.swift) tries the strict PNG and TIFF readers.
Either reader can use [`Exact16Rows`](../../Sources/ChromaIO/Exact16Rows.swift) to copy words into straight UInt16
tiles, repeat Gray into RGB, fill absent alpha with 65535 and attach the file's color characterization.
If the row path rejects the file's layout or throws, import falls through to ImageIO. Compressed blocks that can't be
decoded in a supported TIFF layout fail the open. Padding after a full block, or a missing end code, is accepted. `FileIO.maximumRasterBytes` bounds the decoded allocation
at the size of the stored samples, so an 8-bit image may have twice the pixels of a 16-bit one. A larger image fails with `IOError.tooLarge`,
which doesn't call the file damaged.

- `Exact16PNG` reads static, noninterlaced PNG types 0, 2, 4 and 6 and validates chunk CRCs and
  Deflate termination. It uses the same color chunk reader as the ImageIO path. Interlacing and metadata that
  require ImageIO use its decoded sample provider.
- [`Exact16TIFF`](../../Sources/ChromaIO/Exact16TIFF.swift) reads unsigned, contiguous RGB or BlackIsZero Gray strips and tiles with optional unassociated
  alpha, in either byte order. It supports classic TIFF and BigTIFF, with raw, LZW and Deflate blocks
  and horizontal differencing. ImageIO handles other layouts, including PackBits, planar storage and orientation.
  `ImageTiles.decodedSamples` copies straight provider words directly, including color under zero alpha,
  and unassociates associated alpha with integer rounding. `Planar16TIFF` decodes the separate alpha
  blocks that ImageIO omits when it combines the color planes. When the provider layout is unsupported, RGB draws
  at Float32 in its source profile before rounding to UInt16. Managed Gray rejects unsupported provider layouts.
- Direct export requires actual size, 16-bit PNG or TIFF, and a [direct working raster](#paste-place-and-clipboard-precision)
  stored as UInt16 in a 16-bit document. The output covers the canvas at the raster's document offset, with zero
  words in blank areas. The writer scans the existing tiles for opacity and streams PNG scanlines or
  TIFF strips with unassociated alpha when needed. It embeds the original ICC bytes when requested.
  This route stores the canvas’s decoded sample values, including color under zero alpha.
- Recomposited flat exports use `MetalCompositeBands` with Float32 exact compositing for every
  supported format. The selected encoder and PNG depth set the destination quantization.
  The [shared band scaler](#flat-formats-and-memory-use) filters associated samples before the
  row encoder converts them to the requested depth. Independent PNG and TIFF decoding tests
  compare the resulting words to a Double reference within one code. Use Chroma or layered PSD
  to retain layer data outside the canvas.
- [`SliceExport.write`](../../Sources/ChromaUI/App/SliceExport.swift) and [`ArtboardExport.write`](../../Sources/ChromaUI/App/ArtboardExport.swift)
  use scoped Float32 bands for exact batches to write 16-bit PNG or 8-bit JPEG. Slice batches also write TIFF
  with the saved TIFF compression choice.
  [`Exact16ExportTests`](../../Tests/ChromaDocumentTests/Exact16ExportTests.swift) compares decoded batch PNGs
  to a Double reference within one code and checks JPEG depth and dimensions.

### CMYK interchange

[`PSDInkChannels`](../../Sources/ChromaIO/PSDInkChannels.swift) converts between positive native codes and PSD’s complemented
process channels. Layer transparency has its own channel. [`PSDWriter.writeCMYK`](../../Sources/ChromaIO/PSDWriter.swift) writes the
merged image from process values with separate coverage. It preserves original ICC bytes in resources.
Layer extents include hidden inks. Layer and group clipping flags remain editable in PSD, PSB and Chroma. [`PSDReader.read`](../../Sources/ChromaIO/PSDReader.swift) restores the embedded profile or assumes
Generic CMYK if absent. An explicit untagged flag (1041) survives Color Settings substitution and native
saves. PSD and PSB omit an assumed CMYK profile only when that flag is set. If both ICC bytes and the
flag are present, both survive. Assigning a profile replaces the source policy.
The reader rejects extra spot/saved-selection channels and unsupported ink-layer features.
[`PSDReader.readMask`](../../Sources/ChromaIO/PSDReader.swift) keeps byte-expandable CMYK masks in the
legacy byte storage and stores other 16-bit CMYK mask codes as words.

[`TIFFProfile`](../../Sources/ChromaIO/TIFFProfile.swift) requires TIFF with four process channels and at most
one recognized alpha channel. [`CMYKTIFF.read`](../../Sources/ChromaIO/CMYKTIFF.swift) preserves exact ICC bytes from tag
34675 or assumes Generic CMYK. It checks the 8- or 16-bit integer layout, handles orientation and byte order, and
unassociates premultiplied CMYK when possible. The result is one ink raster.
`CMYKTIFF.write` merges native ink rows into contiguous TIFF strips and embeds the exact ICC bytes.

[`CMYKJPEG`](../../Sources/ChromaIO/CMYKJPEG.swift) reads baseline and progressive four-component JPEGs.
Markerless CMYK stores positive ink codes. APP14 transform 0 denotes complemented CMYK, and transform 2
denotes YCCK. ImageIO decodes the four channels, including YCCK's coded color transform. The reader
copies device samples with the file's polarity into one opaque 8-bit ink raster. APP2 ICC chunks are
reassembled by sequence number, independently of ImageIO. Untagged input uses Generic CMYK, with the
Color Settings default applied on Open. JPEG uses the same EXIF orientation and photo metadata handling
as other ImageIO imports. The frame dimensions and scan lengths are checked before pixel decoding.

JPEG export writes four 8-bit channels with the selected quality and the exact working ICC inside
the atomic write. The sequential provider shares the printing path's bounded ink bands and rounds the
associated inks over paper to bytes. Opacity, masks and partial coverage affect the ink on paper.
The JPEG dimensions and flat raster allocation limit apply before encoding.

### Lab interchange

Lab PSD/PSB uses PrismColor's D50 `.psd` encoding with a separate alpha plane.
`PSDWriter.makeResources` omits the carrier ICC. [`LabFileSamples`](../../Sources/ChromaIO/LabFileSamples.swift)
provides `surface` and `tile` for unpacking samples in `PSDReader` and `TIFFLab`, and `encode` for
writing bands through `PSDMergedChannels` and `TIFFLab`. `PSDWriter` uses the same helper to read straight layer samples.

[`TIFFLab.read`](../../Sources/ChromaIO/TIFFLab.swift) selects CIELab or ICCLab from photometric 8 or 9 and
rejects JPEG compression. It presents the samples as RGB and hides ICC tag 34675 during ImageIO decompression
to bypass color matching. `TIFFLab.write` emits CIELab strips and embeds Generic Lab when profile embedding
is enabled. It stores unassociated alpha when the composite has coverage below one.

`AppModel.open` uses the compatible Color Settings RGB default as the Lab carrier, with system sRGB as fallback.
Open and export use the selected intent and black point compensation. Integer carriers clip and quantize RGB,
which can change Lab codes on export. During PSD import, `PSDLabImport` checks the reverse conversion
of raster tiles until any channel differs by more than one code at the original depth.
With the three built-in RGB matrix profiles and the default owned conversion, only tiles
containing a channel at zero or full scale need the reverse check. Other routes check every tile.
This allows integer rounding. Larger differences or an unavailable reverse transform require Save As.

## Flat formats and memory use

On the ImageIO path, [`RasterIO.read`](../../Sources/ChromaIO/RasterIO.swift) decodes the primary image, applies
orientation and chooses storage from the source model and depth. It recognizes fax-compressed bilevel TIFF even when
ImageIO expands it to Gray. Non-CMYK flat images become one position-locked Background raster.

For native floating-point and coded HDR imports, `RasterIO.checkFloatImport` allows up to
2 GiB of Float32 tiles, counting padding on the right and bottom. This keeps the same pixel budget
as a 16-bit image. Bitmap contexts and ordinary images promoted to Float32 for Place retain their
1 GiB limit. OpenEXR and Radiance keep their separate size checks.

Above 1 GiB of tiles, the direct TIFF reader imports contiguous Float32 RGB with optional unassociated
alpha in bands of up to 256 rows. It handles raw, LZW and Deflate strips and tiles without a predictor.
Other layouts, including rotations and planar channels, use ImageIO, which may materialize the full
source in its provider. Canceling a row read stops the import before any fallback.

Native CMYK flat import supports [TIFF and JPEG](#cmyk-interchange). Open and Place both accept JPEG XL and
JPEG 2000. [`JPEG2000Header`](../../Sources/ChromaIO/JPEG2000Header.swift) handles boxed files and raw
codestreams. It reads display or capture resolution from JP2 when present. JPEG XL and JPEG 2000 are
rejected if ImageIO exposes samples narrower than the file declares.

[`RasterICC`](../../Sources/ChromaIO/RasterICC.swift) extracts container ICC bytes without calling
`CGColorSpace.copyICCData()`. It supports PNG iCCP, segmented JPEG APP2, classic and BigTIFF ICC fields,
a HEIF or AVIF primary item's ICC color property, WebP ICCP, BMP V5, JPEG 2000 color boxes and GIF ICC extensions.
JPEG XL's compressed color characterization is taken from the color space ImageIO attaches to its decoded samples.

[`RasterColorTag`](../../Sources/ChromaIO/RasterColorTag.swift) resolves PNG color chunks in precedence order
defined by [PNG Third Edition](https://www.w3.org/TR/png-3/): supported `cICP`, `iCCP`,
`sRGB`, then `gAMA` with optional `cHRM`. A lone `gAMA` uses the sRGB primaries. Gamma 45455 with sRGB
chromaticities selects sRGB. SDR Gray uses a one-channel profile. HEIF and AVIF use the primary item's `nclx`
when it has no ICC. Both coded color formats share PrismColor's H.273 primaries and transfer mapping.
ImageIO handles HEIF and AVIF matrix and range decoding to RGB. Unrecognized tags, including narrow-range
PNG `cICP`, fall through to the next usable characterization.

[`CodedHDRRaster`](../../Sources/ChromaIO/CodedHDRRaster.swift) reads PQ and HLG codes directly from
ImageIO's integer sample provider with HDR decoding enabled. Open and Place produce premultiplied Float32
RGB in a linear ICC with the file's primaries. Grayscale codes fill all three RGB channels. PQ uses the
ST 2084 EOTF. HLG uses the BT.2100 inverse OETF and reference OOTF with gamma 1.2 and a 1000 cd/m² peak.
Both use BT.2408 reference white at 203 cd/m² for 1.0 and retain values above 1. An unsupported provider
layout or transfer falls through to the remaining color sources. For coded HDR in HEIF containers, Open,
Place and clipboard decoding serialize the provider copy because ImageIO can report a complete image but
return no bytes under concurrent load. A missing copy gets one retry. If it still fails, decoding stops
so the HDR codes cannot be mistaken for ordinary RGB. Tile conversion runs outside the lock.

Supported alternatives to ICC count as embedded color characterizations. PNG, HEIC and AVIF exports embed the
matching ICC using the same path as an imported ICC. With no usable characterization, `WorkingColorProfile.fileRGB`
and `fileGray` assume system sRGB and Generic Gray Gamma 2.2. CMYK readers assume Generic CMYK. Open can
substitute a [Color Settings default](ui.md#color-profiles) through `AssumedProfiles`, as the settings are when the person opens it (`OpeningColors`).
An unsupported container with an ImageIO-reported ICC, a damaged ICC payload or a profile for a different
model produces an open error. `ImageTiles` copies accessible device samples for managed Gray and
[16-bit import](#16-bit-flat-files). RGB drawing uses the source profile.

[`RasterICCExport`](../../Sources/ChromaIO/RasterICCExport.swift) inserts or restores exact ICC bytes in ImageIO
PNG, JPEG, HEIC, AVIF, WebP, GIF and BMP inside the atomic save. WebP adds or updates its extended header and
ICCP chunk, GIF uses the ICC application extension, and BMP uses an embedded profile in its V5 header.
WebP, GIF and BMP receive device codes so the encoder cannot convert the RGB samples before the
profile is attached. `RasterIO.bitmapImage` decodes tagged BMP through an untagged header and the RGB
import path reattaches the file's exact profile. With embedding off the writer removes encoder-supplied ICC
data. HEIC and AVIF use sRGB primaries and transfer when embedding is off.
[`RasterExportLayout`](../../Sources/ChromaIO/RasterExportLayout.swift) chooses a profile for the exported channels:
RGB exports use the RGB working profile or carrier. Monochrome PNG, TIFF and JPEG use the document's
Gray profile or a one-channel profile with the tagged Gray32 working curve. Assumed and explicitly
untagged Gray32 documents use Generic Gray Gamma 2.2 when embedding. With embedding off, monochrome
files keep the device codes, while tagged Gray documents exported to RGB encode the colors in sRGB.
Lab TIFF embeds Generic Lab when requested.
Bitmap and Lab PSD use their format-defined color encodings. Export fixes their ICC setting off and keeps
untagged PSD round trips untagged where the working profile is only an interpretation of the file.

| Document mode | Flat export available through [`ExportFormat.unavailableReason(in:)`](../../Sources/ChromaIO/DocumentIO.swift) |
| --- | --- |
| RGB, Grayscale, Bitmap, Lab | PNG, JPEG, HEIC, AVIF, TIFF, WebP, GIF, BMP, OpenEXR and Radiance are offered. [`RasterExportLayout`](../../Sources/ChromaIO/RasterExportLayout.swift) preserves Bitmap and Grayscale in TIFF and writes Grayscale channels in PNG and JPEG. When it expands managed Gray into RGB, it uses the Gray carrier for tagged exports and renders sRGB colors for untagged exports. Lab TIFF uses `TIFFLab`. |
| CMYK | [`DocumentIO.exportInks`](../../Sources/ChromaIO/DocumentIO.swift) admits TIFF and JPEG as flat choices. It requires actual size and the embedded working profile for TIFF, JPEG, PSD and Chroma. Quick Export is gated too. |

[`RasterExportLayout`](../../Sources/ChromaIO/RasterExportLayout.swift) requests 16-bit channels for PNG/TIFF when selected. TIFF
also honors document depth and packs Bitmap. AVIF normally stores 8-bit color and alpha. Its higher
precision setting stores 10-bit color and 8-bit alpha. JPEG and BMP flatten transparency over white.
GIF, HEIC and WebP receive premultiplied input. Straight RGB PNG, AVIF and TIFF convert Float32 composite rows
directly to the requested integer channel depth. [`RasterIO.destinationType`](../../Sources/ChromaIO/RasterIO.swift) checks encoder availability
on the host. Export As, Quick Export, slices and artboards offer AVIF when ImageIO lists its encoder.
Export As offers WebP on the same basis. App AVIF exports run serially on a dispatch queue so the
software encoder can schedule its work without occupying the cooperative executor.

[`Compositor.exportSource`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) materializes composites up to three million
pixels when the document uses neither Float32 storage nor the exact 16-bit path. All other composites use
[`MetalCompositeBands`](../../Sources/ChromaRender/Export/MetalCompositeBands.swift), with two reusable
readback slots and serial borrowed access. [`RasterIO.write`](../../Sources/ChromaIO/RasterIO.swift) uses a sequential ImageIO
provider for 8-bit PNG and JPEG and a positional provider for the other ImageIO encoders. The data consumer sends
encoded chunks to the atomic file transaction. The 16-bit PNG writer stages converted composite rows on disk
while it determines whether the file needs alpha. Scaled exports request Float32 compositor bands and
[`ScaledExportBands`](../../Sources/ChromaIO/ScaledExportBands.swift) resamples associated Float32 samples
for every flat writer. It area-averages when shrinking and applies Catmull–Rom interpolation when enlarging.
It retains one output band and up to four horizontally filtered rows. ImageIO manages its own encoder buffers.
File exports stream encoded chunks, and in-memory PNG for previews and the clipboard uses the same row provider.

[`TIFFStripWriter`](../../Sources/ChromaIO/TIFFStripWriter.swift) writes contiguous strips for RGB, Gray, Bitmap,
CMYK and Lab. TIFF export offers None, LZW and ZIP (Deflate), with LZW as the default. Compressed 8- and
16-bit integer samples use horizontal differencing. Packed Bitmap and Float32 skip the predictor. TIFF
tags include straight alpha only when needed. A band source determines opacity during its one composite
pass. If transparency first appears after the writer has flushed opaque strips, it reads those compressed
strips back through temporary storage, inserts full alpha and re-encodes them with the final channel layout.
The writer streams the first strip immediately. It then predicts and compresses up to one strip per active
processor in parallel and writes each batch in row order. Uncompressed strips go straight to disk. Strip
scratch is bounded independently of canvas height. Before writing, the writer rejects an image whose
worst-case encoded size could exceed the classic TIFF 4 GiB offset limit.

[`PSDMergedChannels`](../../Sources/ChromaIO/PSDMergedChannels.swift) spools merged bands by plane in temporary files
for PSD plane order. Lab uses this path even with a materialized composite, which `PSDWriter.write` wraps as
a band source. `DocumentIO.writePSD` can write other materialized RGB-backed composites directly. Native CMYK PSD
has its own row writer.

### HDR interchange

[`OpenEXR`](../../Sources/ChromaIO/OpenEXR.swift) validates the single-part scanline header and chunk table
before ImageIO decoding. It copies the packed floating-point provider samples as associated RGB or replicated
luminance. The display window is the canvas, and the data window places the raster in it. The chromaticities supply a linear ICC, defaulting
to Rec. 709 primaries with D65. Tiled, multipart and deep files are outside this path.
[OpenEXR file layout](https://openexr.com/en/latest/OpenEXRFileLayout.html)

[`Radiance`](../../Sources/ChromaIO/Radiance.swift) reads RGBE scanlines in either axis order and combines
`EXPOSURE` and `COLORCORR` to recover the original linear values. `PRIMARIES` describes the
ICC, with Radiance primaries and equal-energy white as the default. Both formats open as one RGB Float32
raster. Radiance XYZE is outside the RGBE path.
[Radiance picture format](https://radsite.lbl.gov/radiance/refer/Notes/picture_format.html)

HDR export uses associated Float32 compositor bands or native Float32 rows for an eligible single raster.
[`LinearExport`](../../Sources/ChromaIO/HDRRaster.swift) decodes matrix-profile channels in their own
primaries and passes linear samples directly. A profile represented only by lookup tables converts to linear sRGB.
Both writers include RGB chromaticities. OpenEXR writes uncompressed scanlines with associated alpha and
defaults to half through 16-bit documents and full float for 32-bit documents. Radiance composites over white
and writes nonnegative RGBE samples, using planar runs from 8 through 32,767 pixels per scanline and flat pixels
outside that range. Scaling uses bounded Float32 bands, and both writers use the atomic file transaction.

## Printing

A page shows what Export shows: the visible composite, in the document's own profile, with transparency as paper.
macOS converts it for the printer. Printing reads a snapshot and changes neither the document nor its history.

| Piece | Role |
| --- | --- |
| [`DocumentPrinting`](../../Sources/ChromaUI/App/Printing/DocumentPrinting.swift) | Refuses with `EditorSession.printReason`, settles the document, and runs an `NSPrintOperation`. `EditorSession.printInfo` and `printOptions` keep the settings of a document's last print while it is open. `AppModel.printOptions` is the last scale used, which other documents start with. None of it is saved, and `NSPrintInfo.shared` is only copied. |
| [`PrintLayout`](../../Sources/ChromaUI/App/Printing/PrintLayout.swift) | Places the image on whole sheets. Scale to fit fills the printable area. Actual size uses `Document.resolution`, a separate vertical print density when present, and the pixel aspect ratio. An image that fits the sheet is one page even where the printer can't reach its edges, and a larger one spreads over the printable area of several pages, left to right and then down. Page Setup's scale multiplies either choice. |
| [`PrintJob` and `PrintView`](../../Sources/ChromaUI/App/Printing/PrintJob.swift) | Draw a page. The panel's preview asks for a responsive rendering and gets a small thumbnail. A print draws each page as one image. |
| [`PrintRaster`](../../Sources/ChromaIO/PrintRaster.swift) | That image: 8 bits per channel for documents of up to 8 bits and 16 for the rest, tagged with the working profile. Native CMYK keeps its inks and exact ICC bytes. Lab, Bitmap and 32-bit Grayscale print in their RGB working profile. Rows are composited in bands as Core Graphics reads them. An image of 1200 or more pixels per printed inch is averaged in whole blocks down to 600 or more. |
| [`PrintAccessory`](../../Sources/ChromaUI/App/Printing/PrintAccessory.swift) | The panel's scale and centering controls, and the size and page count they give. The panel redraws its preview when `revision` changes. |

AppKit draws the pages on a thread of its own (`canSpawnSeparateThread`), so `PrintJob` and the overrides in `PrintView`
are free of the main actor, and `CurrentPrint` reads the thread's operation through Objective-C because Swift traps on
those properties off the main actor. Core Graphics reads each page image twice, first to hash it. The progress sheet's
Cancel changes the job disposition, which a page checks before each band. A page that fails cancels the job.

Tests print with every panel off and a file destination, then read the PDF. A job with any other destination can make
AppKit ask for a printer.

## Save ordering, identity and quit

Slice and artboard batches reserve filenames with Unicode case folding before writing. Names such as
`Straße` and `Strasse` receive distinct destinations even on a case-insensitive volume.

[`DocumentActions.write`](../../Sources/ChromaUI/App/DocumentActions.swift) ends pending tool edits before capturing the committed
document, current history entry and pixel aspect.

Everything that writes to a chosen file goes through `DocumentActions.inOrder`: saves, and through `DocumentActions.export`
Export, Quick Export and slice and artboard batches. A write runs once the earlier ones that share any of its
destinations have ended, whether or not they succeeded, so the last request decides what the file holds. Writes to other
files don't wait. Queue an export when the person accepts the destination, before anything yields the main actor.
A save also follows the previous save from the same session, and Save during a pending Save As follows its destination.
[`SaveDestination`](../../Sources/ChromaUI/Session/SaveDestination.swift) identifies the parent directory by device/inode
plus a filename folded only on a case-insensitive volume. This works for a new filename. Unknown destination identities
conservatively serialize.
The PSD warning keeps the same resolved destination, document and history entry through the decision,
even if an earlier Save As finishes while it is open. Any subsequent edits stay unsaved.
Export and Quick Export resolve the selected path before waiting for edits.

`EditorSession.fileRecord` holds the [`FileRecord`](../../Sources/ChromaUI/Session/FileRecord.swift) of what the window
last read or wrote: number, size, modification date and, on local disks that keep file numbers, change time. When all
match, nothing changed. When only the size matches, the contents decide, because tags, permissions, renames, sync tools and
backups change the rest too. `rememberingContents` reads a file that the window can save to once more in the background
and keeps its digest, but not from a server, and stops when a newer record takes its place. Without a digest, a new change
time alone counts as a tag, a new number on a server as nothing, and anything else as a change. An edit of the same size isn't noticed if it keeps the date and lands during that read, or lands within the same rounded date (two
seconds on FAT) on a disk without change times.
- **Moved.** If nothing has the old name, Save follows the file to its new place on the same volume (`FileRecord.moved`),
  also when only the case of its name changed, but not into the Trash, to another file type or to a second hard link.
- **Missing, replaced or changed.** `DocumentActions.approve` asks with `FileChangeWarning` before a save or an export
  replaces it. Cancel leaves the files alone and the document edited. Save also asks when another window took the file over.

What a write may replace is fixed when the person asks for it: the window's own file for Save, and for Save As and exports
what is there when they accept the panel, recorded before anything yields the main actor. A batch records its files before
it asks about replacing them. That approval covers exactly that file, or a free name, so even a new change time makes it
ask. Only an earlier write of the same window in the queue moves it on. What another window writes there meanwhile can be
the only copy of its document, so Save, Save As and Export all ask before replacing it. A
[`WriteClaim`](../../Sources/ChromaUI/Session/WriteClaim.swift) holds it as the replacement policy. If the file changed or
disappeared while the new one was being encoded, the write asks and encodes again.

One window owns a file (`AppModel.owners`), by the file as well as by its name. Before a write, a window whose file was
moved away from that name gets the new name instead. Save As over another window's file gives it to the window that saved
last. The other one keeps its document, never saved and without a file (`EditorSession.loseFile`). An export takes no file
over: the window that saves there is marked unsaved and asks at its next Save. So is the exporting window when it came from
that file, a flat picture too, because no state in its history is the one on disk until the next Save. Imports that were
only read from a file, such as pages of one multipage picture, stay as they are.

On success [`EditorSession.markSaved`](../../Sources/ChromaUI/App/DocumentActions.swift) records the captured state. [`EditorSession.refreshSavedState`](../../Sources/ChromaUI/Session/EditorSession.swift)
compares both history entry and pixel aspect, so newer edits or an Undo during a write can leave the
window dirty. [`DocumentActions.confirmClose`](../../Sources/ChromaUI/App/DocumentActions.swift) waits for the session's
[running edit](editing.md#pending-state-and-the-command-boundary), all its outstanding saves and any export over its own
file before it decides, then asks only about what they left unsaved. Other exports don't hold it up. Requests to close
the same session share one question and its answer.

Before releasing a clean document, Close and Quit check that its file is still there, including under a new name
that `FileRecord.moved` can identify. If the file is missing, the window marks the document unsaved and explains
why it asks to save. Save keeps its usual checks before recreating the file. The lookups run off the main thread
with one half-second deadline for all windows. A timeout or a permissions error doesn't establish a deletion.
Answers that arrive after the deadline or a new save are ignored.

[`ChromaAppDelegate.terminationDecision`](../../Sources/ChromaUI/App/ChromaAppDelegate.swift) resolves pending edits and defers quit while
edits are on a worker and while saves or exports are outstanding, then reevaluates dirty sessions before review.
After each answer it starts over, because a document can become edited while Quit asks about another one. A document that
the person chose not to save comes up again only when its `EditorSession.editState` changed since. A save or an export
that fails meanwhile (`AppModel.failedWrites`) calls the quit off, so its error is seen.

While Close or Quit waits for an edit (`finishRunningEdit`) or a write (`finishWrite`), it asks after half a second whether
to cancel or to stop the work, so a worker that never returns can't keep a window or the app open. The question never holds
the main thread and goes away when the work ends or has a question of its own. It is a sheet, or a window of its own when
the document's window is closed or shows another sheet, as the Export dialog does until its export ends.
Stopping a write closes its `WriteClaim`, which decides under one lock whether the stop or the next replacement comes
first. After the stop nothing more is granted, and Close, Quit and the queue go on at once. A replacement granted before
can still take place, so the write stays in the queue for that one file until its worker returns, even without a window.
Windows follow each replacement that took place (`inOrder`'s `replaced`), also when it is reported after the stop. Until
then the windows that save there count as unsaved. No local write waits for a server to say where an earlier write goes
(`SaveDestination.server`).

## Tests that guard this

| Test file | What it catches |
| --- | --- |
| [NativePathTests.swift](../../Tests/ChromaIOTests/NativePathTests.swift) | Optional path fields, the container version, and round-trip geometry and active path identity. |
| [NativeAnnotationsTests.swift](../../Tests/ChromaIOTests/NativeAnnotationsTests.swift) | `documentsWithoutAnnotationsWriteNeitherField` and `readKeepsOnlyAnnotationsTheDocumentCanHold` read the manifest through the header and check the optional fields. |
| [NativeV12Tests.swift](../../Tests/ChromaIOTests/NativeV12Tests.swift) | `readsLegacyContainer` and `predictorRoundTripsRawBits` exercise old containers and lossless tile coding. |
| [NativeDocumentTests.swift](../../Tests/ChromaIOTests/NativeDocumentTests.swift) | `roundTrip` and `emptyLayerTreeAndSelectionPresence` check native editable state. |
| [CMYKPSDPlateTests.swift](../../Tests/ChromaIOTests/CMYKPSDPlateTests.swift) | `layerAndMergedChannels` and `maskPrecision` inspect plate encoding and mask limits. |
| [PSDAnnotationTests.swift](../../Tests/ChromaIOTests/PSDAnnotationTests.swift) | `roundTripDocumentAnnotations` checks the PSD resource layout and editable annotations in RGB and native CMYK PSD and PSB. `ignoresDamagedOptionalResourcePayloads` checks malformed metadata and adjacent resource recovery. `pathsBeyondThePSDRangeAreReportedAndRefused` holds the save question and the writer to the same limit. |
| [PSDGuideArtboardTests.swift](../../Tests/ChromaIOTests/PSDGuideArtboardTests.swift) | Hand-written resource and descriptor bytes, board-edge compositing in each supported layered RGB, Grayscale and Lab depth, and recovery from damaged optional data. |
| [BandedExportTests.swift](../../Tests/ChromaIOTests/BandedExportTests.swift) | `failedReadPreservesDestination` guards atomic replacement on provider failure. |
| [DocumentPrintingTests.swift](../../Tests/ChromaDocumentTests/DocumentPrintingTests.swift) | Placement and page count at both scales, colors and profiles in each mode read back from the PDF, averaging, the settled snapshot, refusal, cancelling and remembered settings. |
| [DocumentSaveOrderingTests.swift](../../Tests/ChromaDocumentTests/DocumentSaveOrderingTests.swift) | `newDestinationCaseAliasesSerializeAcrossWindows` and `quitAwaitsSaveThenReviewsUndoState` guard save order and quit. `closeWaitsForTheSaveThatCoversTheEdits` and `closeAsksOnceAboutWhatASaveLeaves` guard closing during a save. |
| [SaveDestinationTests.swift](../../Tests/ChromaDocumentTests/SaveDestinationTests.swift), [FileRecordTests.swift](../../Tests/ChromaDocumentTests/FileRecordTests.swift) | Close and Quit after a rename or deletion, including a stalled lookup. Save after its file was renamed, deleted, replaced or edited outside, native and PSD, with each answer. Own saves and tags that must not ask, what a panel approved, volumes without stable file numbers, and two windows saving or exporting to one file. |
| [QuitReviewTests.swift](../../Tests/ChromaDocumentTests/QuitReviewTests.swift) | Documents that become edited while Quit or Close asks, and discarded ones that aren't asked about twice. Saves, exports and edits that never end, with a free, a closed and a busy window, and what counts as saved after they were stopped. A stopped save that still replaces its file, two saves of which one is stopped, and an export over the window's own file. Exports that fail during Quit. |
| [RunningEditTests.swift](../../Tests/ChromaDocumentTests/RunningEditTests.swift) | Closing and quitting during Place, Paste, profile and mode conversion and a CMYK Cut, with a pending save, a failure, and a worker that never returns. |
| [ExportOrderingTests.swift](../../Tests/ChromaDocumentTests/ExportOrderingTests.swift) | Saves, exports and batches to one file in both orders, after a failure and through a link, unrelated files and a stuck server that nobody waits for, and quitting during an export. |
