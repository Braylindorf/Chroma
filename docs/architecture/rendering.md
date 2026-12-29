# Rendering

Read this before changing viewport compositing, presentation, GPU caches or readback. The format and
lifetime of source pixels are described in [Pixels and color](pixels-and-color.md). File encoders and
their buffering behavior are covered in [Files](files.md).

## From an edit to a drawable

1. On the main actor, [`CanvasRenderer.updateDocument(_:dirty:)`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) accepts the document
   snapshot and its document-space damage together. `invalidate` unions pending rectangles. A full
   invalidation supersedes smaller hints. `replaceDocument` updates the target when bounds change
   and drops prepared and queued frames when the working ICC digest changes or the document enters
   or leaves CMYK or Float32 presentation. The renderer configures the drawable's color-space tag.
   See [RGB and Grayscale presentation](#rgb-and-grayscale-presentation).
2. [`CanvasRenderer.schedulePreparation`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) coalesces setters from the same input event.
   After a 100 ms pause, paint at a settled viewport can send its snapshot to a free worker
   during the input handler. The view supplies selection changes first. Continuous strokes keep
   coalescing, with one pending snapshot and accumulated damage during preparation or submission.
   The main actor owns view and layer geometry, visibility, viewport, selection, frame scheduling and
   in-flight presentation state. It captures the inputs for a slice of work on its serial preparation
   queue. [`CanvasTarget.covering`](../../Sources/ChromaRender/Canvas/CanvasTarget.swift) maps the visible view back into document pixels and
   selects a padded target and a power-of-two level from zoom, pixel aspect, backing scale and limits.
3. On that queue, [`CanvasPreparation.prepare`](../../Sources/ChromaRender/Canvas/CanvasPreparation.swift) builds a `CanvasFrame` with an image,
   its target, optional overview and selection edges, pipelines and refinement state. A large cold
   viewport may present a coarser initial frame. Subsequent slices prioritize visible regions.
   A small dab can update a settled coarse level while a finer target waits. Transform previews and
   native inks have their own branches. If preparation throws, the renderer keeps the last frame and
   retries once with full damage. A coarse preview during that retry can still need refinement.
   A second failure waits for new input even if an intermediate frame succeeded. See
   [`ViewportComposite.renderFrame`](../../Sources/ChromaRender/Compositor/ViewportComposite.swift).
   [`DisplayOverview`](../../Sources/ChromaRender/Compositor/DisplayOverview.swift) can reject a stale preview
   from the active top-level layer’s raster and mask revisions before constructing a render plan. A cache hit still
   requires the complete layer state, including nested content and blend settings.
4. [`CanvasRenderer.draw(in:)`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) pairs the captured view size with its drawable size,
   viewport and prepared frame. Panning can reproject available pixels while new coverage is prepared.
   The first viewport change after a pause can reproject immediately. Continued changes follow
   the display link. The main actor schedules the draw on the same serial queue as preparation,
   ordering reads of the current frame ahead of writes for the next revision.
5. [`CanvasPresentation.submit`](../../Sources/ChromaRender/Canvas/CanvasPresentation.swift) acquires the drawable directly from the CAMetalLayer,
   checks visibility and checks that its dimensions still match the captured geometry. A stale resize
   drawable is dropped. [`encodeCanvasFrame`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) maps the document into the drawable.
   The transparency checkerboard follows the document origin and axes. Its squares stay eight points
   wide and tall on screen at every zoom and pixel aspect ratio.
   The layer has two drawables to limit the queue of older frames. By default, while the worker waits
   for a drawable, new edits accumulate damage on the main actor. After submission, the next preparation
   takes the newest snapshot, including those edits. GPU completion frees the presentation slot.
   A positive drawable presentation time is evidence that a sampled frame reached the display.

A new window starts drawing after its first occlusion notification, so its first frame reaches the screen
after the window does. Until then (`CanvasRenderer.onNextPresent`), [`CanvasNSView`](../../Sources/ChromaUI/Canvas/CanvasNSView.swift)
has the overlay fill a new document's rectangle with `EditorSession.openingFill`, its opaque background,
instead of showing pasteboard color.

The worker can acquire a drawable and wait on GPU work without blocking input. Keep layer configuration
on the main actor. In particular, [`CanvasRenderer.mtkView(_:drawableSizeWillChange:)`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift)
updates the layer’s drawable size because the worker bypasses the view’s normal draw-and-resize path.

At fractional zoom, `CanvasTarget.covering` retains the source grid down to two-thirds of a device
pixel per document pixel when the texture budget allows it. When a texel covers more than one device
pixel along both axes, `CanvasRegionShader` limits interpolation to the device-pixel footprint at texel
edges. Minification uses mipmaps and zoom at 200% and above uses nearest sampling.
For a level canvas at integer device magnification, `CanvasUniformsCPU` aligns the origin to the
drawable's pixel grid. This prevents a fractional pan offset from blending neighboring source
pixels at Actual Pixels. The viewport stays in points for input and geometry.

## Queues, residency and lifetimes

Use each [`Compositor`](../../Sources/ChromaRender/Compositor/Compositor.swift) instance from a single serial executor for stateful rendering.
The [session](../../Sources/ChromaUI/Session/EditorSession.swift) owns the tools’ compositor. Its [panel sampler](../../Sources/ChromaUI/Components/ImageSampling.swift)
uses the background `panelPreview` path. [`CanvasRenderer`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) gives
its separate instance to `CanvasPreparation` on the serial preparation queue. Export creates a fresh compositor for
the file worker or band producer. [Native-ink layer thumbnails](../../Sources/ChromaUI/Panels/LayerThumbnail.swift) also create their own.

During Free Transform, each layer in the sample substitutes its raster, linked mask or both in the
ordinary render plan. Clipping, group isolation, blend modes and layer styles use the same passes as
a committed edit. `TransformPreviewRenderer` prepares drawing commands from captured text and shape
geometry once per gesture. It adds ink outside the stored cache to display damage and draws affected
chunks in the destination grid. Raster layers, lifted selections and the 16-bit vector caches a commit resamples
(`VectorGeometry.redraws`) use immutable preview sources. When the commit permutes stored vector pixels,
`TransformPreview.drawingAffine` skips redrawing geometry so half-pixel edges stay on the same samples.
At full resolution, a stored vector plane too large for the source budget is sampled one visible chunk
at a time. The inverse permutation gives the source crop, which needs no mipmaps or filtering halo.
Linked patterns still follow `vectorAffine`. Large layer sets share a source-texture budget and can use a coarser
viewport grid during the preview. The canvas presents the entire sample and its handles together and
returns to the requested viewport grid after commit or cancel.

An adjusted linked pixel mask is resampled before feathering. The preview scales its radius by the
same local area factor as the commit, samples a document-aligned crop with a complete halo, applies
the settled mask's separable box kernels on the GPU, and applies density as it returns to the
display grid. The immutable mask source has mip levels for coarse cells. At strong minification the
preview can use a coarser feather grid to bound work by the viewport. The mask's default coverage
supplies the halo beyond its stored plane. The transformed vector outline keeps its own feather;
the two preview planes combine in the display grid. Damage includes the old and new feather support,
and styled layers sample coverage across their effect halos.

A [bent](editing.md#warp) sample is drawn by `chroma_warp_preview` from the same captured textures. `WarpNet` holds the
surface's triangles, as fine as the display grid needs and no finer for a larger layer, and lists for each 8-pixel square
the cells that reach it. The kernel finds the covering triangles, the exact place in Float32 and the same sixteen samples on
edges and folds as `WarpResampler`, so the preview has the commit's edges. Bent shapes are drawn from their captured pixels
until the commit draws their outlines.

The Metal 4 display queue is the default on supported GPUs, with the classic queue as fallback.
See [`MetalContext.init`](../../Sources/ChromaRender/Metal/MetalContext.swift).

| Work | Queue and ordering |
| --- | --- |
| Viewport composite, panel display preview and drawable presentation | [`MetalContext.makeFrameCommand`](../../Sources/ChromaRender/Metal/Metal4FrameQueue.swift) selects the Metal 4 display queue when the device supports the family and creates a queue. The classic queue handles fallback and the explicit `CHROMA_METAL_BACKEND=legacy` setting. [`FrameCommand`](../../Sources/ChromaRender/Metal/FrameCommand.swift) abstracts encoding and submission. |
| Cold coarse bootstrap | [`Metal4FrameQueue.commitBootstrap`](../../Sources/ChromaRender/Metal/Metal4FrameQueue.swift) allows the classic queue to produce the initial image. A shared event orders subsequent Metal 4 reads after that submission. |
| Exact CPU readback, filters and export bands | [`Compositor.makeCompositeCommand`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift), [`FilterEngine`](../../Sources/ChromaRender/Filters/FilterEngine.swift) and [`MetalCompositeBands`](../../Sources/ChromaRender/Export/MetalCompositeBands.swift) use the classic queue (`MetalContext.queue`). |

[`Metal4Frame.prepareComputeWork`](../../Sources/ChromaRender/Metal/Metal4FrameQueue.swift) inserts device-visibility
barriers between dependent operations because dispatches and copies can share one native encoder.
[`Metal4FrameQueue`](../../Sources/ChromaRender/Metal/Metal4FrameQueue.swift) recycles completed encoding slots. It can attach a persistent
residency set to the queue. [`Metal4Residency.Lease`](../../Sources/ChromaRender/Metal/Metal4Residency.swift) ties a binding to its backing
allocation. The cache and the submission share a lease. A submitted frame must retain its leases until
completion because eviction can occur while the GPU is still reading. Unregistered resources can use
per-command residency. The drawable supplies its layer’s residency set at presentation.

[`DisplayHeapPool`](../../Sources/ChromaRender/Metal/DisplayHeapPool.swift) packs display and scratch resources into private heap pages and
parameter buffers into shared pages. It checks alignment, available space and a budget per usage.
Released memory becomes reusable when Metal releases its resources. A tile’s no-copy CPU allocation
has a separate lifetime from heap allocations. See [Pixels and color](pixels-and-color.md#ownership-versions-and-masks).
On warning or critical memory pressure, `CanvasRenderer` purges its compositor caches, shared layer textures,
the display overview and idle Metal 4 slots on the preparation queue.

## Damage and reusable pixels

A dirty rectangle is a hint from an editor. An undo can reinstate an
old tile, a mask can move, and a layer property can change without writing any pixels. The following
state lets two compositors use the same immutable uploads while updating their own frames.

[`RenderTextureLRU`](../../Sources/ChromaRender/Compositor/RenderTextureLRU.swift) keeps keys linked in
order of use. Reads and replacements move a key to the newest end. After submission, trimming
visits only the entries it evicts, even when a single dab changes a few tiles in a large pyramid.
The cache charges each binding's byte cost and ignores inserts larger than the budget.

| State | What determines reuse |
| --- | --- |
| [`CompositeDamage`](../../Sources/ChromaRender/Compositor/Compositor+Damage.swift) | Each compositor tracks per-layer surface revisions, coordinate-to-version maps and enabled mask revisions. Added, edited and removed tiles damage their placed bounds. [`ViewportComposite.update`](../../Sources/ChromaRender/Compositor/ViewportComposite.swift) also compares canvas, render plan, transform, style extent and target. |
| [`LayerTextureStore`](../../Sources/ChromaRender/Compositor/LayerTextureCache.swift) | A bounded device-wide store keys ordinary tiles by format and version, uniform tiles by format and full pixel bits, and mask uploads by revision and crop. Each pass’s `LayerTextureCache` captures immutable bindings for its region. |
| [`LayerPyramid`](../../Sources/ChromaRender/Compositor/LayerPyramid.swift) | Downsampled tiles depend on the source format, contributing tile versions, grid geometry and partial canvas edge. A box can cross into right, bottom and diagonal neighbors at a nonaligned offset. Mask keys include revision, crop, factor, origin, outside value and edge. |
| [`ViewportComposite.CheckpointKey`](../../Sources/ChromaRender/Compositor/ViewportComposite.swift) | A checkpoint covers a canvas, chunk, grid and layer-prefix count. Reuse also checks dependencies within the chunk. The split stays at a clipping-chain boundary so restoring a prefix preserves the clipping base. |
| [`DisplayOverview.cached`](../../Sources/ChromaRender/Compositor/DisplayOverview.swift) | A shared immutable overview holds working-encoded pixels. Reuse checks bounds and display layer state, including global light. The overview can seed progressive display and supply a coarse image to panels. |
| [`ThumbnailKey`](../../Sources/ChromaUI/Components/ImageSampling.swift) | Layer thumbnails key on the working profile for RGB-backed rasters and live fills, or the ink profile for native ink rasters. A live fill’s settings are part of the key. |
| [`LayerStyleCache.TileKey`](../../Sources/ChromaRender/Compositor/LayerStyleCache.swift) | Geometry is indexed by layer and effect rectangle. Reuse checks layer signatures, source tile versions in the effect halo, mask and transform revisions and alignment. The backdrop can change independently. |

Vector masks draw coverage with Core Graphics on the preparation queue, in the current display grid
or at document resolution for readback. `LayerTextureStore` keys these uploads by the mask revisions,
pixel-mask placement and default, grid, crop and precision. The composite samples the product through
its existing mask input, including for clipping bases, adjustment layers, groups and styles. CPU
sampling uses bounded vector tiles. Native ink rendering uses the same combined coverage.
For adjusted masks, `LayerCoverage` feathers each mask in document-space crops with a
complete kernel halo, applies density, and multiplies the results before averaging into
the display grid. Feather radii from 32 px use a document-aligned power-of-two cell
size of at most one sixteenth of the radius. Pixel masks box-average into those
cells, while vector masks draw into the same grid. Bilinear reconstruction uses the
cell centers and remains independent of the crop and display scale. Each crop reads the
same outside value, so an edge can cross stored mask, composite and export boundaries
without seams. A pixel mask with `featherCanvas` repeats its outer samples for the blur where a side
coincides with that canvas. This includes the part of the last cell beyond the right or bottom edge.
Moving a side off the edge restores its normal outside coverage. Brush publications carry the recent document-space edits, and damage
includes the feather and interpolation support. A move damages both mask positions. Expanding a mask
starts a fresh coverage revision because its local crops can now address different pixels.
A mask resolves its Boolean boundary before placement or perspective subdivision. For an inverted area,
`LayerCoverage` samples outside the boundary and preserves the pixel mask's outside code. Projective placement
and affine translation reuse the source boundary.

Projective shape previews sample the immutable raster cache through the pixel transform preview.
A projective commit redraws the fitted cubic outline with `ShapeRenderer` in the document’s tile
format. An independent shape stroke retains its authored width. A Line shape projects its painted
shaft and arrowheads as a filled outline.

Word layer masks upload as R16Unorm for direct sampling and use an R32Float box reduction for
coarse display. `LayerTextureStore` caches whether a word-mask revision is fully revealing. A fully
revealing plane with a white outside value uses the same constant coverage at every display level.
Float32 readback of 32-bit documents samples both byte and word coverage in Float32. Display
compositing samples word coverage in Float32 and byte coverage in half precision. The composite
target follows its normal display format.

[`DisplayGrid`](../../Sources/ChromaRender/Compositor/DisplayGrid.swift) anchors every level at document (0, 0). Keep partial-edge and negative-origin
handling consistent in downsampling and presentation. [`ViewportComposite.renderFrame`](../../Sources/ChromaRender/Compositor/ViewportComposite.swift)
discards incremental state after a failed frame. A pending provisional region still needs refinement
even if the next edit supplies an empty dirty hint.

At reduced zoom, progressive refinement builds smaller backdrop checkpoints than a settled
viewport uses. On a cache miss, the settled compositor can assemble a larger checkpoint with
one GPU blit pass if the smaller pieces cover it exactly and every lower layer still matches.
Otherwise it composites the lower layers as usual. The assembled texture uses the existing
checkpoint budget and follows the same invalidation rules.

RGBA16U uses a shader-read `rgba16Unorm` texture over the tile allocation, with an upload in
the same format if the linear binding fails. `CompositePlane.tileFormat` identifies raw tiles and
their association. Both backends read UInt16 taps as float and associate each tap before compositing
or filtering. Derived planes and pyramid levels are already premultiplied. The display may round in its
half-float intermediates. Layered PSD export reads the original words from storage.

### Clipping chains

[`CompositePass.compositeClippingChain`](../../Sources/ChromaRender/Compositor/CompositePass.swift) applies
consecutive clipped siblings in stack order to the base’s straight colors. Each adjustment mixes its blend
result into those colors using its opacity and mask, preserving alpha. The stack takes the base’s coverage, mask, opacity and blend mode when it meets the
backdrop, unless the base [blends on its own](#blending-groups). An unclipped adjustment acts on the composite below it. An adjustment has no independent
coverage to serve as a clipping base. A clipped layer at the bottom of a sibling stack renders as
unclipped and can serve as the base for the clips above it.
[`CPUComposite`](../../Sources/ChromaCore/Blending/CPUComposite.swift) applies the same chain rules to point
samples for `TrimComposite` and the native PNG preview.
The CPU samples Pattern Overlay followed by Gradient Overlay, using the placed raster or the canvas
and any masks that shape the gradient. Effects with geometric masks and native inks use dedicated renderers.

### Fill

Fill is extra opacity in most blend modes. Color Burn, Linear Burn, Color Dodge, Linear Dodge (Add) and Vivid Light
have a source color that leaves the backdrop alone, `BlendMode.fillNeutral`. There Fill moves the source toward that color
before the blend, while opacity and masks still weight the result, so a half-filled layer burns or dodges
less instead of fading a full-strength result. Where the backdrop is transparent there is nothing to blend with and Fill is
coverage. Such layers use the kernel `chroma_composite_fill`, so the others don't check for it at every pixel. The rule covers layers, isolated groups, clipping bases and adjustments in
[`BlendMath.composite`](../../Sources/ChromaCore/Blending/BlendMath.swift), `CPUComposite` and `chroma_composite_at`.

A Pass Through group at 100% Fill with no visible clips composites its children straight onto the backdrop, and its
opacity and mask mix that result back. Below 100% or with a visible clip, even an empty one, the children composite
onto a plane of their own. Its alpha supplies the clipping coverage. The stack draws as Normal at opacity times Fill.
An adjustment inside the group then changes only the group's pixels. A child in another blend mode still sees the
backdrop. `CompositePlane.group` hands it to
`chroma_composite_group_backdrop`, which weights it by `(Fill + a) / (1 + a)` for a child of coverage `a`. At 100% Fill
that is the whole backdrop, so nothing jumps for such children as Fill reaches 100%.
Exterior effects use the same backdrop even on a Normal child. Their own coverage, including the
layer opacity and mask, determines how much shows through. A shadow that also lies under the content
uses its full coverage on both sides of the edge.

A layer whose effects draw something, `LayerStyle.drawsEffects`, takes Fill in the style shader, which draws the
[effects on the content](#effects-on-the-composite). An effect can be on and draw nothing: Stroke Emboss needs an enabled Stroke, and Pattern Overlay its
pattern. Rendering, `Layer.fillIsNotOpacity` and `Layer.activeKnockout` all ask that property. CMYK documents multiply
Fill into Opacity in every blend mode.

### Knockout

`Layer.knockout` lets a layer cut through what lies below it. There is no control for it. It arrives in PSD files. Within the
layer's shape, its coverage times mask and opacity, the stack below is replaced by a deeper backdrop, and the layer's
color blends with that backdrop using its Fill. At 0% Fill only the deeper backdrop shows.

- `shallow` shows what is below the nearest group, or acts like `deep` outside a group.
- `deep` shows the Background, which is the bottom layer of the document when it holds pixels and its position is locked, or
  transparency without one.
- A group drawn on its own plane ends both. Knockouts can reach below a Pass Through group only at full Fill,
  without an artboard, effects that draw something, a knockout of its own or a visible clipped layer above it.
- A group can cut too, with its composited children as the shape. A Pass Through group that cuts composites like a Normal one.
- Adjustments, artboards and layers whose effects draw something ignore it, `Layer.activeKnockout`. So do clipped layers,
  including everything inside a clipped Pass Through group, which still passes through if it has a knockout. A clipping base cuts with the colors of its whole chain. CMYK
  documents refuse a knockout.

[`BlendMath.knockOut`](../../Sources/ChromaCore/Blending/BlendMath.swift) is the reference and `chroma_composite_knockout`
the kernel. `CompositePass` keeps a copy of the backdrop under a Pass Through group only when a direct child cuts to it.
The Background is drawn as its own texture only when a visible layer reaches it, `Layer.revealsBackground`. A composite of
some layers, as for Merge Down, still exposes a Background that isn't among them, `RenderLayer.isOnlyExposed`. The cached layer
signatures record which layer is exposed, so locking or unlocking the Background redraws the canvas and previews. They also
record `GroupContent.showsOnlyItself`, `isMeasuredClipped` and `Layer.measuredStack`, which only an `inputOfAdjustment` document sets, so that
`HistogramReader` tells two inputs apart.
Merging layers with a knockout that reaches below them can change the picture, because the merged pixels can't cut into
layers outside the merge.

### Gradient Fill layers

[`GradientFill`](../../Sources/ChromaCore/Model/GradientFill.swift) fills the canvas. Center offset is a
fraction of the reference width and height. With layer alignment enabled, the reference is the canvas
intersected with enabled finite mask bounds. A mask with nonzero outside coverage does not restrict
the reference. A missing or empty intersection uses the canvas.

`Gradient.color(at:)` and `lut` use the same segment sampler. Classic interpolates encoded components,
Linear uses linear-light sRGB and Perceptual uses OKLab. Smooth uses an empirical two-stop curve in
OKLab independent of the smoothness setting. It approximates more complex ramps.

For the other methods the sampler first remaps the position so the segment midpoint maps to 0.5.
It evaluates a cubic Hermite spline in the interpolation space, with straight alpha as a fourth
channel. Each stop's tangent is half the difference between the next and previous stop values,
repeating the first and last values at the boundaries. Stop spacing affects the position only.
For linear result L, Hermite result H and smoothness fraction s, the sampler clamps each channel
of L + s(H − L) between its two segment endpoints. Default native ramps use encoded components
with no smoothing. The 256-entry lookup table can soften abrupt steps.

The fill, Gradient Overlay and gradient strokes share the Metal gradient coordinate and Float32 lookup
functions in `LayerStyleShaders`. Reduced display cells sample in document coordinates, and partial
readback and export bands use the same origin. The screen uses the same half-float composite as other
layers. Exact readback and export use Float32. `LayerStyleCache` owns the raw fill tiles and their ramp
data. Their inputs are the fill settings, alignment, layer ID and display grid. The compositor blends
the raw tiles through the normal layer path, so a sibling stroke and a mask edit that leaves alignment
unchanged reuse the source. The CPU composite and explicit raster bakes sample the same Float32 table.

Linear gradients created in Chroma span the projection of the whole frame. A linear Gradient Fill
or Gradient Overlay imported from PSD uses a line through the center ending at the first pair of
edges it meets. At unit scale, `GradientFill.pixelGeometry` floors each endpoint to a pixel index
and uses their midpoint, which can fall between pixel centers. At other scales, it truncates each
scaled half-axis component toward zero about the center pixel. The CPU and Metal use the same
half-axis and midpoint. A transform maps both, switching to a continuous native line if the
transformed endpoints cannot be represented on the pixel grid.

For nonlinear fills and effects, `GradientFill.pixelGeometry` projects the direction from the frame
center to the first edge. At unit scale it floors the endpoint and center separately. At other
scales it truncates each scaled component toward zero. A zero-length result uses the continuous
vector. The center sample is at pixel index floor(size / 2), plus the fill displacement.
Radial uses distance divided by axis length. Reflected uses the absolute projection, and diamond
sums the absolute projections along the axis and its perpendicular. Angle uses one clockwise
turn from the axis. Scale changes the axis but never the turn count. A transform maps
the center pixel and resolved axis into the destination frame and chooses the nearest pixel
displacement. The fill keeps its drawing convention through later edits.
A gradient Stroke expands the frame on each side by the outside portion of its width, rounded
up to a whole pixel with a minimum of one. It samples from the central pixel of that frame.

### Pattern Fill and Pattern Overlay

[`PatternFill`](../../Sources/ChromaCore/Model/PatternFill.swift) repeats a shared pixel tile
from a document-space origin. It retains its authored scale and angle and composes affine document edits
with them, including nonuniform resizing and reflection. Linking makes layer moves and affine
transforms carry the pattern origin with the layer. Canvas edits carry linked and unlinked periods alike.

CPU and Metal read associated color from the same buffers, and a tile aligned at 100% keeps its native
samples. [`PatternFillGrid`](../../Sources/ChromaCore/Model/PatternFillGrid.swift) decides how any other
placement lands on document pixels:

- **Scale.** A scale of 50% or less starts from the repeated tile averaged 2 × 2 from its origin until the
  scale that remains is above 50%. An odd side keeps its length and spans two repeats.
- **Upright tiles** blend neighboring texels, wrapping at the repeat, at pixel index / remaining scale.
  There is no half-pixel offset, so the origin's own pixel shows the first texel unchanged. When no scale
  remains, the origin rounds to a whole pixel.
- **Turned tiles** are resized once to a whole pixel size with a cubic, first rows and then columns. The rest
  of the angle after quarter turns, at most 45°, uses a cubic with 1/128-texel phases along the rows and then
  the columns. Neither step reads across the repeat.
- **Placement.** Each turned copy starts on a whole pixel. The copy whose ideal area holds a pixel's top
  left corner draws it. Origins round up from the ideal lattice except for the row of an oblique enlargement,
  which rounds down.
- **Oblique enlargement.** The lattice uses the rounded dimensions. The intermediate resize instead takes
  the whole columns and includes the last row, even on an integral height. The two cubic passes account for
  the end of the projected edge and the rise of one column. An edge row repeats its horizontal samples
  unchanged when the vertical pass needs pixels beyond that edge.
- **The far edge.** On a quarter turn a copy keeps its first texel at its origin, with one exception on one axis.
  At 90° and 180° the far row of a copy also covers its first row, and at −90° its far column covers its first
  column. That takes a resize that changed the length of this side, and a new length of at least 16 pixels.

The rule reproduces pictures that other software stored in PSD files. Few files cover some of its parts:

| Part | What the files show |
| --- | --- |
| Reducing a turned tile | Two scales, 75% and 80%. The line between them is fixed by those two points alone. Below 75% the kernel runs to the plain average at 50%, and above 80% to the unchanged texel at 100%. No file shows those ranges. They are chosen so that the scale slider doesn't jump at either end. |
| Enlarging a turned tile | 150% and 200% on quarter turns. At other angles the sizing and phase rule is inferred from 946 × 946 tiles at 150% and 30°, with and without a phase, and 363% and −30.85°. Other sizes and angles remain unverified against stored pictures. |
| Angles | 30°, −30.85° and quarter turns. Other angles, among them 45°, where the tile moves to the next quarter turn, follow the same steps unchecked. |
| The far edge of a copy | Sides of 16, 30, 60 and 80 pixels, each at one scale and one turn, and all with a changed length. Shorter sides and sides that keep their length, as at 99% and 101%, are not in any file. They keep every texel. One column of the 16-pixel copy differs from the rule. |
| Tiles | Even sides for turned tiles, and opaque 8-bit color. |

An upright tile and a turned one use different filters, and a level is dropped right above 50%. The files show both
sides of these two steps, so the picture changes visibly there. The same goes for 100% and an enlargement at other
angles than quarter turns.

Whole choices must not hang on rounding, since transforms and other files return 45° as 44.99999999999999°. The
grid therefore counts scales in 1/1,024,000,000 and angles in 0.00001°, and it compares whole numbers from there on.
Percentages with four decimals and ratios such as 513/1024 are whole steps, so the last bit of a resize doesn't decide.
Half a step moves a repeat by less than 0.03 pixels across 300,000. The size and spacing of a turned tile take the exact scale
instead, since a rounded one can lose a pixel on a long side. Both count in 2⁻²⁶ pixels, and halves round up
for the lattice.

Stored values stay as they were authored. There is no tolerance around limits, so 49.9996% and 50% are different
scales. Any turn off a quarter, however small, can move a copy to the next pixel.

Moving a canvas by whole pixels, flipping it or turning it by a quarter moves the pixels that are already there. Those
edits only change the frame that pixels are counted in, which is read from the signs and the order of the basis. The
rest of the angle keeps every bit. They round the stored origin to 2⁻³² pixels, so that they add up exactly. Every other
transform keeps the origin as computed, because a later enlargement would magnify what it loses. Only the choice of
texels counts origins in 2⁻²⁰ pixels. Ties are settled in the frame the pattern was authored in. That frame takes the
quarter turns nearest to a free transform.

Opaque byte tiles round to whole codes after every averaging and cubic pass. Other tiles only clamp the
cubic's overshoot, and Float32 color stays unclamped. `PatternFillTurn` holds the angle in fixed point, so
both sides choose the same copy, texels and phases. A tile that a turned enlargement would grow beyond
2²⁰ texels is read through a table of weights instead of being stored. Transforms can ask for far larger tiles
than the panels. If the sides of a resized tile add up to 2¹⁸ pixels or more, it is sampled smoothly. Turned and
enlarged patterns have Metal kernels of their own, since their code slows down every other pattern in a shared
one.

Skewed or stretched tiles and placements whose `usesPixelGrid` is missing use a
periodic pyramid instead. Its area-reduced levels and wrapped bilinear taps
sample at pixel centers and handle minification without dark borders at the repeat.

A display cell that covers several document pixels averages those pixels of the full view, for smooth placements too.
A cell at the right or bottom edge averages only its pixels on the canvas.
Smooth levels alone would lose bands that whole pixels form, such as those of a fine checker at 51%. A cell of
up to 8 × 8 pixels counts each one. A larger cell counts 64 that are spread over it with a fixed jitter, so it is an
estimate. Smooth tiles read a level that covers the share of each sample. Only placements whose `usesPixelGrid` is
missing keep one smooth sample per cell, at the level of the whole cell.

`LayerStyleCache` retains the raw visible fill tiles
and bounds GPU lookup buffers independently of the canvas size. Both Metal queues dispatch the fill
kernel through `CompositePass`, then apply the ordinary layer masks, opacity, blending, effects, and clipping.

Pattern Overlay samples the same way inside the layer-style composite, below the other
effects there. Its alpha and opacity weight the pattern paint, and the layer's
coverage clips the result. Fill leaves the overlay alone. Overlay phase is relative
to a style tile in Metal and is derived from the document origin in Double. The overlay shares the
fill buffer cache and doesn't allocate an overlay-sized raster or a style mask slice.

### Artboard scopes

`CompositePass` renders an artboard's children and background into an isolated plane bounded by the
intersection of its rectangle, the canvas and the render region. The group mask, opacity and blend mode apply
to the result. Artboard isolation keeps child adjustments inside the board even if its blend mode uses Pass
Through. A selected-layer composite clips descendants to their containing board while leaving out that board's
background unless the board itself is included. The rectangle and fill enter `LayerSignature` for damage and
cache invalidation. `CPUComposite` uses the same scope for point sampling.

### Layer effects

`LayerStylePass` uses Float32 source, matte, mask and composition scratch for exact raster and word-mask
effects, exact integer output, and retained or sampled composites of Float32 documents. The Float32
readback path selects effect precision independently of integer output. It builds only the effect
geometry needed for each readback region, including its sampling halo. Numeric readback and
interactive display have separate geometry caches. The viewport uses its display formats.
Chunks in one viewport submission reuse scratch textures by size, format and role. The signed
distance field stays valid across all effects, including when the matte also uses Float32. After
the horizontal blur finishes reading the matte, the vertical pass writes its result back into it.
Source bindings remain local to each chunk, while cached effect geometry stays reusable across frames.

[`LayerStyle`](../../Sources/ChromaCore/Model/LayerStyle.swift) holds shadows, glows, bevel/emboss, satin, color and gradient overlays and
stroke. [`LayerStyleParameters`](../../Sources/ChromaRender/Compositor/LayerStyleParameters.swift) derives extents, blend parameters and light
direction, and holds the effects in drawing order. Inside the layer that is, from bottom to top, Pattern Overlay,
Gradient Overlay, Color Overlay, Satin, Inner Glow and Inner Shadow, as the Layer Style dialog lists them, then Bevel & Emboss and Stroke. [`LayerStyleCache.prepare`](../../Sources/ChromaRender/Compositor/LayerStyleCache.swift) expands damage by the effect reach, including
ancestor padding. The geometry cache includes mask revisions over the effect's sampling halo. The
styled layer's opacity, Fill and blend mode apply after lookup. Inside a styled group, those same
properties on children affect the group's cached pixels. A group’s aligned gradient omits children
with zero effective opacity. At zero Fill, a child with visible effects still contributes its bounds.
A skipped clipping base also excludes its clips.

#### Effects on the composite

An effect blends with the layer as it looks on its backdrop, and neither the layer's blend mode nor its Fill applies to the
effect. Inside the shape, the content meets the backdrop in the layer's mode with its [Fill](#fill), and each effect blends with
that in its own mode. Outside it, shadows, glows and the outer parts of a bevel or stroke blend with the backdrop. A shadow
that the layer doesn't knock out also lies under the content. The two parts are weighted by the shape's coverage, and the
result is mixed into the backdrop by the layer's opacity and mask. A Multiply layer with a Linear Dodge overlay therefore
multiplies first and adds afterwards. Two settings of a layer, its [blending groups](#blending-groups), move clipped layers and some
effects across that line.

`chroma_style_finish` and the `chroma_style_…pattern_finish` kernels, one for each way of reading a pattern, draw that, with the mask and the backdrop of a
[reduced Pass Through group](#fill) bound, and `CompositePass` puts their output in place of the backdrop. In Normal the picture
is the same when the layer's appearance is drawn on its own and blended once, unless reduced Fill leaves backdrop in what an
effect with a blend mode sees or an effect uses a mode whose opacity scales the blend itself (`LayerStyle.scalesEffectOpacity`).
In Color Burn, Linear Burn, Color Dodge, Linear Dodge, Vivid Light, Linear Light, Hard Mix and Difference, an effect's opacity
and coverage scale the color inside the blend (`BlendMath.compositeEffect`, `chroma_effect_composite`) when `usesCoverageDrawing`
is set, while styles without it keep linear fading. Other Normal layers use `chroma_style_composite`, which needs neither texture.
`Layer.drawsEffectsOnComposite` decides for `CompositePass` and `CPUComposite`, which does the same for Pattern and Gradient Overlay. With
default blending groups, the decision is no for Dissolve, which scatters the whole appearance, and for styles without `usesCoverageDrawing`, so documents
from earlier versions keep an appearance blended with the layer's mode. Rasterizing the effects of such a layer can change
the picture, because its pixels only blend as a whole.

#### Blending groups

`Layer.blendsClippedLayersAsGroup` and `Layer.blendsInteriorEffectsAsGroup` say what a layer's blend mode and Fill apply to besides
its own content. They are independent. Layer Style's Blending Options sets them, and PSD files carry them. The first is on by default
and the second off. Interior effects are the three overlays, Satin and Inner Glow. Both also count for groups, Pass Through groups and
artboards. On a Pass Through group or a Normal layer at 100% Fill, only the last row of the table can look different.

| Clipped layers | Interior effects | Order inside the shape |
| --- | --- | --- |
| On | Off | Content and clipped layers meet the backdrop with the mode and Fill, then all effects |
| Off | Off | Content meets the backdrop, then the clipped layers, then all effects |
| On | On | Content, clipped layers and interior effects meet the backdrop, then the other effects |
| Off | On | Content and interior effects meet the backdrop, then the clipped layers, then the other effects |

Inner Shadow, Bevel & Emboss and Stroke always lie above clipped layers. The base's coverage, mask and opacity weight the finished colors in
every row. A clipped layer that blends on its own therefore shows at 0% Fill of its base.

PSD and PSB can turn off `Layer.transparencyShapesLayer`. Then the paint's alpha scales Fill before blending, including in modes
such as Color Burn. Clips blended as a group still supply colors for that paint. Clips that blend independently and effects
instead take their shape from the canvas and the masks, even beyond the painted pixels. Layer opacity still weights the result.
For this setting alone, `LayerStyleCache.Geometry` keeps the paint separately so that its alpha survives the construction of
the effect shape. A cached PSD shape with a transparent gradient (`Layer.effectShapeMask`) and a current-drawing live Gradient Fill
with transparent stops use the same separated-paint path (`Layer.masksShapeEffects`), so strokes and other effects follow the
shape and masks instead of fading with the gradient; cached pixels unclip their baked vector edge before blending so antialiased
edges are not cut twice.

`Layer.separatesClippedLayers` is false where turning the first setting off changes nothing, as on a Normal base at 100% Fill
without grouped effects and with Transparency Shapes Layer on. `CompositePass` then draws the chain as usual. Otherwise `drawStackColors` draws the opaque colors that
the base has on the backdrop into a texture, the clipped layers blend into that, and `chroma_composite_stack` or the style
kernels put the result in place of the backdrop. A clipped adjustment gets those colors as its input too. `inputOfAdjustment`
sets `Layer.measuredStack` on the base, which puts the colors in place of everything below it with the coverage of its content.
A Pass Through base also keeps its backdrop for its children's blend modes. When its clips blend as a group, a clipped
adjustment measures their colors before the base's Fill.
A clipped Pass Through group with reduced Fill gets the stack's colors at their own opacity. An ordinary base under a clipped
group is measured in the same way, so that places where the group's content leaves nothing don't count as black.
The base stays where it is and keeps its Fill, opacity, masks and knockout, because each of them can decide which colors those are.
`CPUComposite` follows the same table. Layer signatures record both
settings.

Merging resets both unless [Merge Down keeps the base’s effects or mode](editing.md#pending-state-and-the-command-boundary).
Rasterizing the effects resets the second. Merge Down bakes a base that separates its clipped layers with
all of them. With such a base anywhere in the merge, also in its groups, it refuses if anything may show below the merge or below any group around it
(`Document.basesLosingTheirBackdrop`). Its reason names one of those bases and counts the others that would still be in the way with that one changed. Only hidden layers, layers at 0% opacity, pixel layers without pixels, groups of those and artboards without
a fill may lie there. A visible knockout above a merge at the top level counts too, because it can show a Background that is part of the merge.
The rule doesn't work out which modes, knockouts or isolated groups in between would keep the colors apart, so it also refuses merges
that would keep the picture. Merges without such a base don't depend on it. CMYK documents refuse such a base, also while
its clipped layers are hidden, and drop both settings on every other layer.

#### Effect geometry

Stroke, Spread and Choke measure the distance to each candidate boundary plus the uncovered
fraction outside (or the covered fraction inside), keeping the minimum. No candidate a pixel
or more beyond the nearest center can win. A fractional center already gives its own coverage.
Bevel and precise glow share the search and use the binary silhouette in a second channel.
Shadows and softer glows use separable triangular weights
proportional to max(0, 1 − distance / radius) over the residual radius. Softer glow divides
the edge response by Range before applying the contour. Precise glow scales the distance response
by 0.5 / Range and clamps it to one. A shadow that the layer knocks out
and the Outer Glow lie only in the part of a pixel outside the shape, under the outer parts of a bevel or stroke, whatever
the Fill. Styles without the coverage drawing flag retain the
binary silhouette, Gaussian weights and power curve, and let the whole layer cover such a shadow once more.

During a mask stroke, a small damaged region shares one source halo across effect tiles. If it can render directly
without a backdrop checkpoint, it also shares that halo across viewport chunks. The separable blur
dispatches only the area its next pass reads. Mask uploads read the crop directly from the live paint snapshot.
A layer-aligned effect gradient uses the source bounds intersected with finite, zero-outside masks that
shape its effects. As for Gradient Fill, alignment uses mask extents, and a change to the extent can redraw
beyond the dab. Linked patterns use their stored placement and follow layer transforms.
During a style bake the effect domain includes off-canvas pixels. Document-aligned effects still
use the document rectangle for their gradient coordinates.

[`LayerStylePass`](../../Sources/ChromaRender/Compositor/LayerStylePass.swift) builds effect geometry from the premultiplied layer composite after multiplying by the masks that shape
effects. Layer Mask Hides Effects and Vector Mask Hides Effects independently move either mask to the
final blend, where it clips the whole appearance. Both switches default to off. Final masks and clipping
on the styled root can reuse geometry. Mask depth can still change scratch precision, and moving a mask
can realign a Gradient Fill, which invalidates the source tiles and geometry together. A child’s final
blend is part of its styled parent’s source, so the parent tracks both mask stages. Each stage uses the mask's
effective density and feather, and a linked transform samples each mask in its destination stage. When adding an effect, account for input pixels outside the
output rectangle in `LayerStyleCache.contentRegion` and dependencies. Otherwise a chunk edge can cut off
a shadow or retain stale geometry. Compare incremental display with a fresh render at the same grid.

## RGB and Grayscale presentation

RGB-backed viewport levels, transform previews and panel overviews composite in working encoding.
`TransformPreviewRenderer` previews linked word masks in Float32 from `r16Unorm` and writes word
coverage. The final transform samples the original CPU mask.

`CompositePass.encode` neutralizes Grayscale and thresholds Bitmap after blending. Bitmap and
32-bit Grayscale use an RGB working profile. For managed Grayscale (`Document.usesGrayProfile`),
the presentation transform uses the gray ICC and reads the neutral device code from red.
Lab blends its RGB carrier and follows that profile's presentation decision in
`Document.convertsCompositeForDisplay`. In 16-bit Lab, composite sampling, Merge, Flatten and
actual-size scoped export can read the carrier through Float32. Copy Merged publishes an RGB PNG
with the carrier profile. Mode conversion, readouts and Lab file interchange evaluate Lab separately. See [CompositePass.swift](../../Sources/ChromaRender/Compositor/CompositePass.swift),
[Document+GrayProfile.swift](../../Sources/ChromaCore/Model/Document+GrayProfile.swift),
[Document.swift](../../Sources/ChromaCore/Model/Document.swift) and [Lab interchange](files.md#lab-interchange).

`WorkingColorProfile.canTag` calls PrismColor's `TaggedPresentation.probe` with the CoreGraphics
space that supplies the layer tag. PrismColor owns eligibility and compares neutral, primary and
secondary ramps to its evaluator. The absolute linear Display P3 channel tolerance is 0.00025,
tightened to 0.000025 at sampled device levels up to and including 1/32. The profile stores the
decision in `usesTaggedPresentation`. See [TaggedPresentation.swift](../../Sources/ChromaCore/Foundation/TaggedPresentation.swift)
and [WorkingColorProfile.swift](../../Sources/ChromaCore/Foundation/WorkingColorProfile.swift).

`WorkingColorProfile.displayConversion` keeps a small LRU of `ProfileDisplayConversion` values by
ICC digest. The canvas kernels use these Display P3 transforms. `InterfaceColors` calls
`displayColor` and `displayImage` so chips and picker previews follow the canvas's tagging or
conversion. See [ProfileDisplayColor.swift](../../Sources/ChromaCore/Foundation/ProfileDisplayColor.swift)
and [InterfaceColors.swift](../../Sources/ChromaUI/Components/InterfaceColors.swift).

For profiles that need conversion, `ProfilePresentation.canvasPipeline` builds
`canvasRegion(managed: true)` and caches success or failure by drawable pixel format and exposure
variant. The fragment samples the frame or overview, unassociates the color, evaluates the linear Display P3 plan and
reassociates before drawing the checkerboard. The device caches the last presentation by ICC
digest. Each managed frame owns its kernel, and Metal 4 submissions retain the coefficient buffer
and LUT texture through completion. See [ProfilePresentation.swift](../../Sources/ChromaRender/Canvas/ProfilePresentation.swift)
and [CanvasRegionShader.swift](../../Sources/ChromaRender/Canvas/CanvasRegionShader.swift).

`ProfileDisplayKernel` requires an owned ICC route, a recognized linear Display P3 plan, and
successful `MetalProgram` and `MetalResources` creation. If the managed pipeline is unavailable,
`CanvasPreparation.prepare` converts the frame and overview before the ordinary draw.
`ProfilePresentation.converted` also serves managed thumbnails and panel previews. It exposes alpha
to the compute kernel through a swizzled texture view. Without a kernel or view, it stages the
composite in shared storage and converts CPU rows using the owned scalar reference or the delegated
platform conversion. These fallbacks apply on both Metal queue backends.
See [ProfileDisplayKernel.swift](../../Sources/ChromaRender/Canvas/ProfileDisplayKernel.swift) and
[CanvasPreparation.swift](../../Sources/ChromaRender/Canvas/CanvasPreparation.swift).

### Float32 canvas exposure

`CanvasRenderer` requests extended dynamic range on its `.rgba16Float` layer while a Float32
document is visible. Depth changes invalidate queued frames and occlusion suspends the request along
with drawing. The layer uses the extended equivalent of a direct RGB tag or extended linear Display
P3 for a managed profile. The system display compositor limits output to the display's headroom.

`CanvasExtendedProfile` keeps tagged encoded samples and selects their transfer for exposure in
linear light. Managed linear profiles carry their range through the ICC matrix. For legacy managed
profiles with a bounded input domain, the Float32 canvas converts the color within that domain and
restores the highlight magnitude in display light. The CPU conversion fallback follows the same
rule. Panel previews and native ink proofing use their regular profile conversion.

The Float32 fragment applies `exp2(stops)` to image light after sampling the viewport or overview
and before adding the checkerboard. It leaves coverage, pasteboard and overlay colors alone.
Selection edges are presented in their own SDR layer. The 8- and 16-bit pipelines use the fragment
without exposure. File writers and Info readouts take values from the document.


## Native-ink display

`CMYKCanvas.render` validates the stack and composites visible Normal ink layers and Normal or
Pass Through groups with their opacity and masks into associated Float32 process and coverage
planes. Each clipping run mixes its clips into the base’s process colors at fixed base coverage.
A hidden base suppresses its run, and a flagged bottom sibling serves as a base. The same rules
apply independently inside groups and in the CPU ink rows used for numeric samples and exports.
`ProfileDisplayKernel` transforms those planes to associated linear Display P3 before
destination transfer curves and clipping. It binds its tables through `FrameComputeEncoder` so
Metal 4 retains them through completion. See [CMYKCanvas.swift](../../Sources/ChromaRender/CMYK/CMYKCanvas.swift)
and [CMYKComposite.swift](../../Sources/ChromaRender/CMYK/CMYKComposite.swift).

If the kernel is unavailable, `CMYKCanvas.cpuTile` composites with `Document.mergedInkRow` and
uses the owned scalar reference when available. Delegated profiles use the ISO-compensated ColorSync
legs in `InkColorTransform`, then decode Display P3 and associate coverage. The GPU and CPU paths
map zero ink to relative paper white. Coarse levels filter the finished display color and normalize partial
canvas edges. Averaging raw inks would change the result of a nonlinear ICC transform.
See [CMYKCompositeSample.swift](../../Sources/ChromaCore/CMYK/CMYKCompositeSample.swift) and
[InkColorTransform.swift](../../Sources/ChromaCore/CMYK/InkColorTransform.swift).

`CMYKCanvas` caches raw bindings by tile version and resets finished proof tiles when the ink ICC
digest changes. Proof tile keys include render dependencies such as layer placement, tile versions,
masks, opacity, clipping bases, document dimensions and level. New textures stay in a batch-local map until the GPU
command completes successfully. Publishing at encode time could expose unwritten pixels after
cancellation. [CMYKCanvas.swift](../../Sources/ChromaRender/CMYK/CMYKCanvas.swift)

## Choose a readback path

For a canvas larger than `Compositor.textureLimit`, `CanvasTarget.covering` bounds the viewport texture by level of detail.
Editable text and shapes in Float32 documents use [`VectorDrawing`](../../Sources/ChromaCore/Vector/VectorDrawing.swift)
to draw associated Float32 bands with Quartz. 8-bit and half-float documents draw half-float bands the same way. Each
band holds about 16 MB, so a large layer never needs all its pixels at once. In Float32, drawing colors and the context use the same
extended-range RGB space so authored components and antialiased coverage reach the cache at
Float32 precision. Rasterizing the editable layer keeps these tiles. Vector shapes have solid fills
and strokes. Gradient overlays use the shared layer-effect pipeline.

Text uses `TextLayout` for both the glyph positions and the inline editor's caret geometry. Character
runs supply Core Text with font, tracking and baseline attributes. The renderer draws shaped runs and
their decoration bars in the destination drawing space, including the associated Float32 intermediate for
exact UInt16. Uniform text uses the single-color line drawing path.

Caps change the letters Core Text gets, never the stored string. `DrawnText` builds them and, where a capital is longer
than its letter (ß, ﬁ), the map between the two. Core Text's indices count drawn letters and every public `TextLayout`
index counts typed ones, so convert with `drawn(_:)` and `typed(_:)`. Small caps use the font's own small capitals for the
letters it has them for. Other letters are capitals at `SmallCapitals.reduction` of the size, which keep the line height,
tracking and decoration bars of the full size.

A run's horizontal and vertical scale is its font's matrix. Advances, metrics, glyph outlines and fallback fonts include
it, but `CTRunGetPositions` doesn't and `CTRunDraw` ignores it. Code that places glyphs multiplies the positions by
`CTRunGetTextMatrix`, and stretched runs draw through a stretched context.

The space between two paragraphs is the first one's space after plus the second one's space before. It lies between their
lines, outside both, and isn't multiplied by the line spacing. A line separator (U+2028) starts a line of the same
paragraph, so it has none.

`TextOutline` turns what the renderer draws into closed cubic contours in document pixels: the glyphs of the same runs at
the same positions, and the bars as rectangles. Every contour winds the same way around what it fills, whatever its font
does, because a nonzero fill would otherwise have a hole where letters or bars cross. A glyph drawn from a picture, an
emoji or a bitmap font's letter, fails with its character. `TextOutlineTests` compares the filled outlines with the drawn
type. Core Graphics antialiases the two with different rasterizers, so compare them enlarged and averaged back.

Core Graphics fills every pixel a path touches when its antialiasing is off, which makes a small shape much heavier than
its outline. `HardEdges` fills the pixels whose centers are inside instead. Shapes, selections and Fill Path draw
through it when antialiasing is off. A stroke thinner than a pixel is drawn one pixel wide so it has no gaps.

A cubic shape's `CubicOutline` stores subpaths and their handles in untransformed document pixels.
`ShapeContent.transform` maps that outline to the canvas. Its `rect` does not define the outline.
`CubicShapeDrawing` fills by nonzero winding, including the implicit closing edge of open contours.
For outlines without operations, open contours get a centered stroke and closed contours use their
combined winding region for inside and outside alignment. A Boolean shape fills and strokes the
resolved boundary. Its local area and most recent stroke geometry are cached on the immutable outline.
The shape's painted alpha supplies Move hit testing. Move and discrete pixel permutations can reuse cached samples. Affine scaling redraws the Béziers
in the document format, including exact UInt16.

RGB-backed precise readback and export render in chunks, including the halo each effect needs across chunk edges. See [LayerStyleChunkingTests](../../Tests/ChromaRenderTests/LayerStyleChunkingTests.swift).

| Consumer | Entry point and result |
| --- | --- |
| Navigator, histogram or panel preview | [`Compositor.panelPreview`](../../Sources/ChromaRender/Compositor/DisplayOverview.swift) reads a coarse overview on a background executor. For RGB-backed documents it returns working and presentation samples, with a histogram of the working samples. For native CMYK, all three results come from the linear Display P3 proof. |
| Histogram of the image going into an adjustment | [`HistogramReader.read`](../../Sources/ChromaRender/Compositor/DisplayOverview.swift) reads the same coarse working samples as `panelPreview`, with its own caches, for a document that isn't on screen. `Document.inputOfAdjustment` in [`AdjustmentInput.swift`](../../Sources/ChromaCore/Adjustments/AdjustmentInput.swift) builds that document following the compositor's clipping and group rules. A change to those rules changes both. The artboards around the adjustment crop it, and masks on the groups around it don't. |
| Tool sampling a rectangle | [`Compositor.sample`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) returns a full-resolution working `PixelBuffer` clipped to document bounds. For native CMYK it returns the display proof. Use [`Document.mergedInks`](../../Sources/ChromaCore/CMYK/CMYKCompositeSample.swift) for process values. |
| Eyedropper and Color Samplers | [`Compositor.samplePrecise`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) returns a clipped rectangle of associated samples. Exact 16-bit and Float32 RGB-backed documents composite into a Float32 target. Other documents read through `sample`. `meanCompositeColor` averages in Double before unassociating. |
| Foreground analysis | [`Compositor.foregroundAnalysisImage`](../../Sources/ChromaRender/Compositor/Compositor+Preview.swift) composites a bounded region. Managed conversion writes half-float and CoreGraphics produces an 8-bit sRGB image for analysis. Use `samplePrecise` for RGB-backed numeric sampling. The CMYK path returns the aligned display-grid rectangle so the mask lands on the same pixels. |
| Whole-document or layer-subset composite | [`Compositor.flatten`](../../Sources/ChromaRender/Compositor/Compositor.swift) synchronously reads a full-resolution `PixelBuffer` and returns an empty buffer on failure. The underlying `readComposite` rejects CMYK subsets. |
| File writer | [`Compositor.exportSource`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) supplies associated working samples. It materializes eligible small composites and streams other composites in [`MetalCompositeBands`](../../Sources/ChromaRender/Export/MetalCompositeBands.swift). The bands use Float32 for exact output or Float32 storage. `exportFloatSource` supplies Float32 bands for HDR encoders. The consumer borrows a band while the producer prepares the next slot. Writers choose the output encoding. See [Lab interchange](files.md#lab-interchange) and [CMYK interchange](files.md#cmyk-interchange). |
| Printed page | [`Compositor.printSource`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) streams one page's area of the canvas in `MetalCompositeBands`. See [Printing](files.md#printing). |
| Flatten Image, Merge Down and Merge Visible in 32-bit documents | `Compositor.rasterizingFloat32` streams the visible stack or layer subset into native tiles. Flatten applies a white matte after blend modes resolve. |
| Layered placement and Copy Merged in 32-bit documents | [`Compositor.placementSource`](../../Sources/ChromaRender/Compositor/Compositor+Readback.swift) provides Float32 working bands. `EditorSession.transfer` passes the source and destination ICC profiles to `rasterizingTransfer`. Copy Merged borrows the same Float32 bands and writes its private clipboard image. See [Paste, Place and clipboard precision](files.md#paste-place-and-clipboard-precision). |

Exact Flatten Image, Merge Down, Merge Visible and Copy Merged use
[`Compositor.rasterizingExact16`](../../Sources/ChromaRender/Compositor/Exact16Composite.swift).
The compositor processes bounded chunks into Float32 textures and uses the same precision for group
and clipping scratch, adjustment results and layer-style geometry. Exact readback prepares
each layer's source within its own effect halo and builds geometry for the requested output.
Rasterizing a single layer style aligns interior chunk edges to effect tiles and uses wider or
taller chunks for thin regions within the same pixel budget.
Adjustments can read the composite
directly when the chunk starts at the texture origin. The compositor applies the Flatten white matte
or Copy Merged selection coverage after the stack resolves. Metal encodes the straight words into a
shared buffer for tiled writeback.

## Float32 adjustment range

The document pixel format selects the domain for [AdjustmentMath](../../Sources/ChromaCore/Adjustments/AdjustmentMath.swift)
and [AdjustmentGPU](../../Sources/ChromaRender/Filters/AdjustmentGPU.swift). A Float32 render target for exact
16-bit output still uses the bounded adjustment domain. Native Float32 adjustment commands and retained
composites evaluate straight RGB in Float32, preserve the source alpha, and write associated Float32
samples. Transparent samples stay zero. Selection, layer opacity and mask coverage weight the result
in associated color. Results outside the representable Float32 range saturate at its finite limits.

| Adjustment | Float32 domain |
| --- | --- |
| Exposure | Applies gain and offset in light, using signed powers to decode and encode negative channels. With neutral offset and gamma it multiplies by the equivalent encoded gain, so opposite stops round-trip within Float32 rounding. |
| Invert, Channel Mixer, legacy Brightness/Contrast | Evaluate the inverse, channel matrix or affine contrast formula with signed, extended RGB. |
| Photo Filter, Color Balance | Evaluate the transmission or tonal shift with extended RGB. Preserve Luminosity offsets the result to the original luma without fitting it to the unit gamut. |
| Levels | Keeps the configured mapping over 0…1. Outside that domain it extends from the boundary value with slope equal to output white minus output black, so reversed and flat output ranges stay monotone and output endpoints still control contrast. |
| Curves | Extends the spline linearly from its first and last knots using the end segment's slope limited to ±1. This preserves the direction and continuity of the curve without extrapolating a cubic or amplifying very narrow segments. Levels and Curves copy identity inputs exactly. |
| Modern Brightness/Contrast, Vibrance, Hue/Saturation, Selective Color | Apply the unit-domain calculation to the positive channels divided by their peak (at least 1), then restore the peak and add back the negative components. Scaling is continuous at white, and identity settings copy the input exactly. |
| Posterize, Threshold, Gradient Map | Use the bounded bins, binary colors or gradient stops. Posterize clamps the input before picking a bin, and Threshold and Gradient Map address the binary output or stops by luminance. |
| Black & White | Runs the bounded grayscale and tint calculation at a peak of at most 1, then restores the peak so bright grays retain their level. |
| Desaturate | Averages the minimum and maximum of the straight channels, including extended and negative samples. |

The Levels and Curves point pickers place control points in 0…1. A white point picked from a
color with a channel above white places that channel's endpoint at 1 and retains its extended result.

## Filters and destructive adjustments

[`FilterEngine`](../../Sources/ChromaRender/Filters/FilterEngine.swift) filters rasters, applies destructive adjustments and
computes RGB and luma histograms. Both histogram paths round to the nearest 8-bit code so a half-float
preview of an 8-bit ramp preserves all 256 bins. A filter can read neighbours outside a selection. Selection coverage weights
the writeback. [FilterPasses](../../Sources/ChromaRender/Filters/FilterPasses.swift) schedules the
[FilterShaders](../../Sources/ChromaRender/Shaders/FilterShaders.swift) kernels. Destructive adjustments and
adjustment layers share [AdjustmentShaders](../../Sources/ChromaRender/Shaders/AdjustmentShaders.swift).

RGB Float32 documents read and write native premultiplied components through
[FloatRaster](../../Sources/ChromaCore/Pixels/FloatRaster.swift) and use `rgba32Float` textures.
Blur, sharpen, Unsharp Mask, High Pass, Add and Reduce Noise, Median, Mosaic, distortions, Offset,
Vignette, Minimum and Maximum preserve signed and over-range color. Median ranks the original
samples by premultiplied Float32 luma across the signed range, with row-major ties. High Pass
uses neutral 0.5 in straight color. Color Halftone, Solarize, Find Edges, Oil Paint and Emboss
use bounded tone for the screen, response, quadrant selection or relief. Float32 RGB sampling
replaces non-finite components with zero, clears samples with invalid alpha, and keeps alpha
within 0…1. Bounded document formats use their bounded filter math.

[FilterTiles](../../Sources/ChromaRender/Filters/FilterTiles.swift) divides large work into
two-dimensional output rectangles. Each reads its halo from the immutable original and
clamps at the same outer source edges as a single texture. Gaussian reduction shares the
full-image grid, Box Blur shares its 64-pixel run boundaries, and Mosaic uses document
coordinates. Ripple and Wave normally read a displacement halo. Clouds render independently in
each output tile from document coordinates and a seed.

Adjustments read only the pixel they change, so `FilterTiles.pointwise` splits a layer or byte mask over 4,096 pixels on
a side without a halo. Each tile passes its document origin, which keeps Gradient Map's dither in place. The layer changes
only when every tile succeeds.

For oversized Radial Blur, Twirl, Pinch, Spherize, Offset and wide displacements,
[SplitFilterSource](../../Sources/ChromaRender/Filters/SplitFilterSource.swift) packs populated
256-pixel source pages into a Metal texture array. Each page carries the next column and row
so a bilinear tap can use one page across a seam. A table maps source coordinates to array
locations. Missing pages read as transparent raster pixels or the mask's outside default.
Source pages use the same associated half- or full-float representation as whole-texture filters.
UInt16 raster and mask results blend against the original words and quantize once at writeback.
Exact UInt16 Offset uses packed GPU bands.

A source whose sides fit Metal’s 16,384-pixel limit uses the single-texture path when the
filter has a whole-texture implementation. Its staging and texture memory scale with the
source area. The area budget sizes subdivided passes for oversized sources. Their read region
normally stays within 2,048 pixels per side, and a broad kernel can expand it by its validated
halo. A subdivided Gaussian tile stays under 7,000 pixels per side including alignment and
both halos. At maximum radius, one Float32 tile uses up to about 2.4 GiB of staging and active
texture storage. Split distortions render output regions of at most 512 × 512 pixels and
check cancellation before each upload or output region and before publishing. The atlas uses
at most 2 GiB or a third of Metal's recommended working set, whichever is smaller. If its page
table or array exceeds the supported budget, or Metal cannot allocate it, the engine uses its
existing bounded gather or halo path. The input raster, copy-on-write output, and undo storage
scale with the affected document.
[Exact16Filter](../../Sources/ChromaRender/Filters/Exact16Filter.swift) stages packed UInt16
words in shared buffers and converts to and from Float32 in Metal. Local filters use bands
that subdivide in both axes as needed. Word output is quantized once after selection blending.

[MaskFilter](../../Sources/ChromaRender/Filters/MaskFilter.swift) feeds opaque gray coverage to
the same passes. Beyond an offset mask’s stored rectangle, the input reads the mask’s outside
default. A selection limits and blends the output on the canvas. Without a selection, output
covers the canvas and the stored rectangle. Only changed coverage extends storage, and equal
output leaves the mask revision and storage intact. Byte masks use half-float passes. Word masks
use Float32 passes or native sample gathers. Both use the same large-source planning for filters.

Brightness/Contrast follows [`BrightnessContrastCurve`](../../Sources/ChromaCore/Adjustments/BrightnessContrastCurve.swift).
Brightness multiplies dark tones by a factor that doubles every 110.5 steps and bends into a shoulder above an output of 58%, so black
and white stay in place. A negative amount is the inverse curve. Contrast then subtracts `0.000975 × amount × sin(2πy)`, which
leaves black, the middle and white alone. The constants are fitted to the tone curves of four measured layers and one
published table, and stay within 3.1 of 255 codes of them, 1 on average. Metal reads the curve from a table of 1,025 entries, or 4,097 for
negative Brightness, which is steep next to white, or evaluates it in the shader for 32-bit. `BrightnessContrastTables` keeps
the last 64 tables for all passes, so a redraw builds one only for settings that changed. Use Legacy scales and offsets tones instead, so
it can lift black or lower white. With `usesEarlierFormula` Brightness is a midtone exposure curve and a negative Contrast fades every tone
toward middle gray.

Hue/Saturation weights each edited range by the pixel's original hue. The two outer angles define
linear fades into and out of the inner angles, including across 0°. The CPU and Metal evaluators
add up the weighted shifts, skipping them for neutral pixels. Lightness comes first. A range's Lightness, limited to
±100, moves every channel toward the color's own largest channel, or its smallest when negative, so a dark color never gets
brighter than its brightest channel. Master Lightness then mixes in white or black. The summed hue and saturation shifts
turn and scale the result. A positive saturation shift `a` divides the saturation by `1 − a`, up to full strength, and a
negative one multiplies it by `1 + a`. Colorize replaces hue and saturation and applies Lightness to the
average of the largest and smallest channels (HSL lightness). The earlier Colorize formula starts from luma.
Colorize and Master-only settings use a single parameter row. Other settings add two rows per active range.
For Hue/Saturation, `usesEarlierFormula` selects separate shader operations that apply the summed Lightness to the L of HSL after the other shifts and multiply Saturation in both directions.
The ranged shader uses precise division for hue and fade weights to keep narrow fades aligned
with the CPU evaluator.

Vibrance uses an approximation fitted to RGB patches with Vibrance alone and with positive and negative
Saturation. It works in light using a 2.2 power. Positive Vibrance increases the channel differences around
a value between the brightest channel and luma. The ratio of the darkest to brightest channel tapers that
increase near full saturation, and red above green reduces it further. Saturation expands or contracts the
channels around luma. Negative Vibrance first reduces HSL saturation, as it does in the earlier formula.
With `usesEarlierFormula` both controls work entirely in HSL.

Selective Color changes a channel by `(−1 − a) × k − a`, where `a` is the amount of its ink and `k` the amount of Black.
Relative multiplies that by `1 − c` for the channel's value `c`. The change is limited to what keeps the channel between 0 and 1
and weighted by how much the pixel belongs to the color range. With `usesEarlierFormula` it is `(1 − a) × (1 − k) − 1`.

Only layers from [files that were drawn that way](files.md#adjustment-formulas) have `usesEarlierFormula`, and their editor
shows a switch for it.

[FilterDialog](../../Sources/ChromaUI/Dialogs/FilterDialogs.swift) passes the session engine to
[`LayerPreview`](../../Sources/ChromaUI/Dialogs/DialogChrome.swift). It debounces slider changes, applies each edit from the
preview base on a worker and commits the final parameters as one history step. An equal mask result leaves history intact.
Cancel restores the base and the mask thumbnail. See [Editing](editing.md#dialog-previews).

## Shaders and backend checks

Keep the CPU and Metal formulas in sync. [BlendMath](../../Sources/ChromaCore/Blending/BlendMath.swift) pairs with
[CompositorShaders](../../Sources/ChromaRender/Shaders/CompositorShaders.swift). [AdjustmentMath](../../Sources/ChromaCore/Adjustments/AdjustmentMath.swift)
pairs with [AdjustmentShaders](../../Sources/ChromaRender/Shaders/AdjustmentShaders.swift) and its parameter encoder,
[AdjustmentGPU](../../Sources/ChromaRender/Filters/AdjustmentGPU.swift). [BlendMathParityTests](../../Tests/ChromaRenderTests/BlendMathParityTests.swift)
and [AdjustmentGPUParityTests](../../Tests/ChromaRenderTests/AdjustmentGPUParityTests.swift) compare the two implementations.

[`ShaderSources.complete`](../../Sources/ChromaRender/Shaders/ShaderSources.swift) is the source of the shared Metal library. Its `all` array starts
with common definitions. The final assembly appends [`ShaderSources.preview`](../../Sources/ChromaRender/Compositor/Compositor+Preview.swift) and
[`ShaderSources.canvasRegion`](../../Sources/ChromaRender/Canvas/CanvasRegionShader.swift) from outside the Shaders directory. Preserve order when
adding shared declarations. The separately generated ICC kernel belongs to
[`ProfileDisplayKernel`](../../Sources/ChromaRender/Canvas/ProfileDisplayKernel.swift), which creates a PrismColor program for a particular transform.

When the Metal toolchain is available, [the app bundler](../../scripts/bundle.sh) compiles
`ShaderSources.complete` and records SHA-256 digests for source and metallib. At launch,
[`MetalContext.bundledLibrary`](../../Sources/ChromaRender/Metal/MetalContext.swift) verifies both digests and tries to load the bytes.
A missing, stale or unusable bundle falls back to runtime compilation of the assembled source.

For a shader change run the render suite and the affected integration presentation tests on the default
backend, then force the classic queue. The parity suite exercises Metal 4 on capable hardware.
See [Metal4ParityTests.swift](../../Tests/ChromaRenderTests/Metal4ParityTests.swift) and [CanvasPresentationTests.swift](../../Tests/ChromaPaintingTests/CanvasPresentationTests.swift).

```sh
swift test --filter ChromaRenderTests
CHROMA_METAL_BACKEND=legacy swift test --filter ChromaRenderTests
swift test --filter CanvasPresentationTests
CHROMA_METAL_BACKEND=legacy swift test --filter CanvasPresentationTests
```

## Display pacing and power

[`CanvasRenderer.presentationTick`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) pauses the display link while waiting for preparation
or completion and when no frame, viewport settling or overlay work remains. On a settled viewport the
completion path can present small edits and ready brush batches immediately. Large brush batches keep
the normal compositing and refinement rules. `setWindowVisible` suspends hidden or detached canvases.
`updateAnimationState` gives ants their own cadence and observes reduced motion.

The opt-in `CHROMA_PAINT_OVERLAP=1` experiment changes when a backlogged stroke takes its next
snapshot. After two consecutive submissions leave paint queued, the renderer compares the age
of the newest input with the time it took to prepare the previous paint frame. If the edit is
fresher than that, preparation starts immediately. Otherwise a small update on a settled,
full-detail canvas can request one drawable on a separate serial queue. The next edit or
the drawable's arrival starts preparation, whichever happens first. The main actor owns the request
through preparation and any previous GPU completion. Only the submission worker waits for its result.
Changes to visibility, display encoding, size or viewport discard the request. A failed acquisition
uses the ordinary redraw retry. First paint after idle, selections, transforms and reduced quality
keep the default scheduling. The experiment uses the same damage, compositor and two synchronized buffers.

[`CanvasRenderer.updatePowerPolicy`](../../Sources/ChromaRender/Canvas/CanvasRenderer.swift) selects reduced quality under Low Power Mode or
serious/critical thermal pressure. The policy affects viewport refinement and ants cadence. The
`CHROMA_CANVAS_REDUCED_QUALITY` override selects this policy explicitly for diagnosis.

## Tests that guard this

| Test file | What it catches |
| --- | --- |
| [ProfilePresentationTests.swift](../../Tests/ChromaRenderTests/ProfilePresentationTests.swift) | Renders the canvas shader offscreen and compares managed output or CoreGraphics-tagged samples to the Double evaluator on ramps and patches, accounting for half-float rounding. Run it on both display backends when changing the plan, alpha binding or profile gate. |
| [CanvasPresentationTests.swift](../../Tests/ChromaPaintingTests/CanvasPresentationTests.swift) | Checks color-space tags, Float32 exposure and stored samples, EDR across visibility and depth changes, and presentation after resize and pan. |
| [CanvasPaintSchedulingTests.swift](../../Tests/ChromaRenderTests/CanvasPaintSchedulingTests.swift) | Holds a drawable request open while edits arrive and checks the presented input sequence, stopped input, retry and window hiding. |
| [LODCompositeTests.swift](../../Tests/ChromaRenderTests/LODCompositeTests.swift) | `lodBoxCrossesTileBoundariesAndPremultiplies` checks neighbor dependencies and alpha at coarse levels. |
| [AdjustmentInputTests.swift](../../Tests/ChromaRenderTests/AdjustmentInputTests.swift), [AdjustmentInputTableTests.swift](../../Tests/ChromaRenderTests/AdjustmentInputTableTests.swift) | `inputOfAdjustment` differing from what the compositor gives the adjustment, across groups, clipping, knockouts, effects, artboards, Fill and masks. The table reads the compositor's side off its pictures and holds `CPUComposite` to it too. `histogramReaderTellsInputsApart` catches a cached histogram for a changed input. |
| [EffectBlendingTests.swift](../../Tests/ChromaRenderTests/EffectBlendingTests.swift) | An effect taking on its layer's blend mode or Fill, in every mode and depth, at soft edges, under masks and in groups. A document from an earlier version changing its look, `CPUComposite` differing from Metal, and an edit leaving old pixels behind |
| [ClippingBlendingTests.swift](../../Tests/ChromaRenderTests/ClippingBlendingTests.swift) | Clipped layers or interior effects joining the wrong side of the [blending groups](#blending-groups) table, in every mode and depth, at soft edges, under masks, in groups and with knockouts. An adjustment measured on other colors than it gets, `CPUComposite` differing from Metal, and a changed setting leaving old pixels behind |
| [RandomStackTests.swift](../../Tests/ChromaDocumentTests/RandomStackTests.swift) | Random stacks with every blend mode, reduced Fill and opacity, knockouts, groups and artboards: Merge Down changing the picture where a base separates its clipped layers, and `inputOfAdjustment` differing between Metal and `CPUComposite` in color, alpha or pixel count. Raise `seeds` for a longer search. |
| [TrimKnockoutTests.swift](../../Tests/ChromaDocumentTests/TrimKnockoutTests.swift) | Trim cropping away what the canvas shows, where `CPUComposite` and Metal disagree on which groups are isolated. Also after reopening the file. |
| [LayerStyleIncrementalTests.swift](../../Tests/ChromaRenderTests/LayerStyleIncrementalTests.swift) | `layerStyleTileEditsMatchFullDisplayAndMipmaps` compares edits against a fresh styled image. |
| [Metal4ParityTests.swift](../../Tests/ChromaRenderTests/Metal4ParityTests.swift) | `metal4ViewportMatchesLegacyBytes` and `queueResidencyRetainsAnEvictedTextureThroughSubmission` check backend agreement and lifetime. |
| [CMYKCanvasTests.swift](../../Tests/ChromaRenderTests/CMYKCanvasTests.swift) | `fallbackPopulatesLinearP3Cache` and `cancelledDisplayBatchCannotPublishUnwrittenTiles` guard transform fallback and cache admission. |
| [CMYKDisplayTests.swift](../../Tests/ChromaRenderTests/CMYKDisplayTests.swift) | Compares the GPU transform with the unclipped Double CPU reference for Generic CMYK at both depths and the press profiles Chroma ships at 16 bits. Random and structured samples must each have ΔE00 ≤ 0.07 at p99 and ≤ 0.12 at maximum. |
| [ICCDisplayParityTests.swift](../../Tests/ChromaRenderTests/ICCDisplayParityTests.swift) | Checks exact opaque paper white, zero and fractional coverage, and ΔE00 ≤ 0.12 against the Double CPU reference after association and half-float storage. |
