# Chroma performance gate

| File | What it is |
| --- | --- |
| `budgets.json` | Absolute caps per metric per config (goals + derived caps), regression thresholds, the headline list |
| `baseline.json` | The accepted numbers the gate compares against (one machine) |
| `results/<date>-<sha>.json` / `.md` | Output of each gate run on this machine: raw per-run metrics, medians, machine, conditions, and the rendered report. Git-ignored |
| `results/ab-*.json` / `.md` | Paired comparison reports. JSON includes the raw metrics and load at the start and end of each process. Git-ignored |

The benchmarks themselves are `Tests/ChromaIntegrationTests/ResourceBenchmarks.swift` (+ `Bench*.swift`).
They use only public API, are opt-in (normal `swift test` skips them), and print `BENCH key=value` lines.

To measure paint frames with the active layer inside an artboard, run the opt-in
`ArtboardDisplayBenchmark` under the measurement lock:

```sh
scripts/bench-lock.sh env CHROMA_BENCH=complex swift test -c release -Xswiftc -enable-testing --filter ArtboardDisplayBenchmark
```

It alternates an ordinary group and an artboard around the same paint layer. It reports fit and 100% viewport
frame medians and 95th percentiles.

To measure Free Transform at fit, set `CHROMA_TRANSFORM_DRAG_LAYERS` to `1` or `20`.
`FreeTransformDragBenchmark` uses 4000 × 3000 pixel layers and reports main-thread pointer time and
completed compositor frame time after the initial preview frame.

```sh
scripts/bench-lock.sh env CHROMA_TRANSFORM_DRAG_LAYERS=20 swift test -c release --jobs 2 -Xswiftc -enable-testing --filter sizedTransformDrag
```

With `CHROMA_TRANSFORM_DRAG_WARP=1` the layers are 6000 × 4000 pixels and the drag is of a warp grid that is already
strongly bent. It also reports frames at 100% and the time of the commit.

## Oversized distortion filters

`LargeDistortionBenchmark` times an RGB8 raster edit after Metal warmup. Select `twirl`,
`pinch`, `spherize` or `radial` with `CHROMA_DISTORTION` and set `CHROMA_DISTORTION_WIDTH`
to 17000 or 16384 for a 6000-pixel-high raster, or to 30000 for a sparse square with 100 tiles.
Use the same fixture on both revisions and alternate their order under the measurement lock.
`/usr/bin/time -l` reports peak process footprint.

## Running it

```sh
scripts/bench-ab.sh <base-revision>                                # complex RGB8, three A/B pairs and three A/A pairs
scripts/bench-ab.sh <base-revision> --sizes simple --scenario resource  # smaller project, skip fresh opens
scripts/bench-ab.sh <base-revision> --mirror /path/to/PrismColor     # offline, with the pinned tag present
```

`bench-ab.sh` builds the base commit and the current working copy once each in release, using isolated
source snapshots and SwiftPM scratch directories inside the checkout. The candidate includes uncommitted
edits and non-ignored additions. The script uses the checkout’s configured SwiftPM mirror or the
`--mirror PATH` override. Each pair runs adjacent processes for the base and candidate, and the next
pair reverses the order. A base-vs-base control pair runs alongside each comparison pair. Every
resource or fresh-open process takes the measurement lock independently.

`--sizes` and `--formats` accept the same lists as the recorded gate. The default runs the resource
benchmark and two fresh opens per arm, for 36 processes after the builds. `--scenario resource` skips
both fresh opens and their budgets. `--pairs N` increases the sample beyond three pairs per comparison.
`--repeats N` controls samples within a timing block (default three).

The report shows the median and best run on each side, the median of the paired candidate/base ratios,
the number of pairs in each direction, and the largest absolute A/A change. A verdict of **real regression**
or **real improvement** requires every pair to move in the same direction by more than 5%, twice the
A/A spread, and 0.01 metric units relative to the base median. Positive values use larger ÷ smaller − 1
in either direction. For zero or negative values the comparison uses differences in metric units and
scales the percentage floor to the magnitude of the base median. A metric that appears on only one revision
is shown as unpaired. Candidate medians are checked independently against all caps for the selected
scenarios. An exit of 1 means a real regression or budget breach, 2 means the comparison could not
complete, and 130 means it was interrupted.

An **inside noise** verdict comes with a `cannot resolve below` threshold. It is an observed limit for that
run. Smaller changes, especially at millisecond scale, can be hidden by load.

```sh
scripts/bench.sh                                   # full gate: simple, medium, complex × rgba8, rgba16u
scripts/bench.sh --sizes complex --formats rgba8   # one config while iterating
scripts/bench.sh --app                             # + real-app idle CPU / footprint (complex doc)
scripts/bench.sh --update-baseline                 # accept this run as the new baseline
scripts/bench.sh --runs 3                          # 3 processes per config, medians across them
```

The full gate builds once
(`swift build -c release -Xswiftc -enable-testing --build-tests`), then runs **each config in its own
process** so memory numbers aren't polluted by the previous one, followed by two fresh-process opens of
the files that run saved. A completed comparison exits 0 on pass or 1 on failure. A build or test failure
can also exit 1 before comparison. Invalid options and report input errors exit 2.

Measure on power. Waiting for a quiet machine stalls the work, because builds and tests run at any time. The lock keeps two measurements from overlapping; it does not
stop builds. Take numbers under whatever load there is (the script records the load average and other test
processes in the results JSON under `config.notes`), and decide a win or a regression with the paired method
in [Measuring](../docs/testing-and-diagnostics.md#measuring), never from one run against the recorded baseline.

One config by hand (prints the BENCH lines). A hand run is not under the measurement lock that `bench.sh`
takes, so wrap it:

```sh
scripts/bench-lock.sh env CHROMA_BENCH=complex CHROMA_BENCH_FORMAT=rgba16u swift test -c release -Xswiftc -enable-testing --filter ResourceBenchmarks
scripts/bench-lock.sh env CHROMA_BENCH_OPEN=/path/doc.chroma swift test -c release -Xswiftc -enable-testing --filter BenchFreshOpen
scripts/bench-app.sh /path/doc.chroma            # real app: settle, idle CPU (30 s), footprint (takes the lock itself)
```

See the [benchmark environment variables](../docs/testing-and-diagnostics.md#environment-variables) for fixture,
sampling and output options.

`GrayProfileBenchmark` runs two paint scenarios on the complex project. `paintFillAndNativeFiles`
converts the fixture to 8-bit Grayscale and also reports fill time, native save and open times,
peak footprint growth during each file operation, and the saved file size.

```sh
scripts/bench-lock.sh env CHROMA_BENCH_GRAY=1 swift test -c release -Xswiftc -enable-testing --filter paintFillAndNativeFiles
```

For `profilePresentation`, set `CHROMA_BENCH_DISPLAY_PROFILE` to an available RGB or Gray catalog ID.
Set `CHROMA_BENCH_FORMAT` to `rgba8`, `rgba16u` or `rgba16f` to select an 8- or 16-bit input fixture.
The RGB case assigns the profile and preserves the stored samples. The Gray case converts the fixture
to managed Grayscale at the same depth using `Document.convertingGrayMode`, so both 16-bit inputs
produce UInt16 Gray storage.

```sh
scripts/bench-lock.sh env CHROMA_BENCH_DISPLAY_PROFILE=gray.gain-20 CHROMA_BENCH_FORMAT=rgba16u swift test -c release -Xswiftc -enable-testing --filter profilePresentation
```

At fit and 100%, both scenarios report the first offscreen viewport frame and the median and p95
for paint frames, main-thread brush drag events, and brush finish from mouse-up through `endPendingToolEdits()`.
The first frame can include profile pipeline creation. Frame timings exclude system display color
matching. See [GrayProfileBenchmark.swift](../Tests/ChromaIntegrationTests/GrayProfileBenchmark.swift).

Compare the complex project’s half-float and exact UInt16 brush in separate release processes,
interleaving the formats for at least three measurements each.

```sh
scripts/bench-lock.sh env CHROMA_BENCH_FORMAT=rgba16f CHROMA_BENCH_EXACT16_BRUSH=half swift test -c release -Xswiftc -enable-testing --filter Exact16BrushBenchmark
scripts/bench-lock.sh env CHROMA_BENCH_FORMAT=rgba16f CHROMA_BENCH_EXACT16_BRUSH=exact swift test -c release -Xswiftc -enable-testing --filter Exact16BrushBenchmark
```

The scenario measures viewport frames at fit and at 100% while the worker publishes changed tiles,
main-thread drag cost, and mouse-up through history commit. A long stroke without canvas renders
reports peak process growth and the portion above the retained footprint after release. The scenario also
reports tile memory and footprint after 50 additional strokes and after undo history eviction. Physical
footprint includes allocator slack.

Set `CHROMA_BENCH_EXACT16_RETOUCH` to a brush-based retouch `ToolID`, such as `dodge`,
`smudge` or `mixerBrush`, to paint the base raster with that tool. The viewport strokes
double back on the same pixels. A queued 360-event stroke on a fresh session measures
final drain and peak and retained process footprint.
The scenario also measures cancellation after a preview is published with more events queued.


`Exact16ConversionBenchmark.project` runs one operation in a fresh process on the complex 6000×4000
fixture. Set `CHROMA_BENCH_EXACT16_CONVERSION` to `rgb`, `gray`, `ink`, `mask`, `filter`, or
`adjustment`, `canvas`, `solarize`, `desaturate`, `boxBlur`, `levels`, `flatten`, `mergeDown`, `mergeVisible`, `copyMerged`, or `contentAwareFill`.
To compare input fixtures, interleave `CHROMA_BENCH_FORMAT=rgba16f` and `rgba16u` for at least three
runs each. Run release tests under `scripts/bench-lock.sh`. The RGB case changes the working profile.
The Gray case converts either input fixture to managed 16-bit Generic Gray before the timer starts.
The timed conversion to `gray.gain-20` uses UInt16 Gray in both cases.
See [Exact16ConversionBenchmark.swift](../Tests/ChromaIntegrationTests/Exact16ConversionBenchmark.swift).

The ink case keeps the layer tree and removes features that native CMYK cannot
represent, using empty raster layers in place of adjustments. The filter and adjustment run
Gaussian Blur and Invert on the base image. Solarize, Desaturate, 20 px Box Blur and Levels also edit the base image.
Canvas Size extends all four edges with a 100-pixel fill. Merge Down composites the first collage
group into the background. Flatten, Merge Visible and Copy Merged composite the full stack.
Copy Merged includes PNG encoding and publication to a private pasteboard. GPU timings exclude
shared Metal context initialization. The mask case reports stroke and final drain. All
cases report process footprint growth and process peak with the output alive.
Content-Aware Fill warms synthesis and measures filling a 100-pixel square on the base raster,
including the command's drain and publication. It also captures peak footprint growth during the fill.

## The projects

| Size | Canvas | Layers | Content |
| --- | --- | ---: | --- |
| simple | 1920×1080 | 5 | Social graphic: background, 2 painted layers, styled headline, styled shape |
| medium | 4000×3000 | 13 | Photo retouch: 12 MP photo, 8 paint layers (2 in a masked group), curves + hue/sat, styled type |
| complex | 6000×4000 | 31 | Poster: 24 MP photo, 20 collage layers in masked/clipped groups with blend modes, 4 adjustments, styled text and shapes |

Each runs in 8-bit (`rgba8`, the app default) and straight UInt16 (`rgba16u`).
Select `rgba16f` for a half-float input fixture. `BenchFreshOpen` includes conversion of half-float
tiles to UInt16 in the read time for 16-bit RGB or Grayscale `.chroma` files, via
`Manifest.promotesAdditiveSixteen`. See [BenchFreshOpen.swift](../Tests/ChromaIntegrationTests/BenchFreshOpen.swift)
and [NativeDocument.swift](../Sources/ChromaIO/NativeDocument.swift).
PSD files use [PSDReader](../Sources/ChromaIO/PSDReader.swift).

Canvas frames are rendered for a 1512×900 pt window at 2× backing through `Compositor.renderViewportFrame`,
which waits for one offscreen frame's GPU work to finish.

## What the metrics mean

Single-shot blocks using `Bench.median` default to three samples and stop early when the samples total
more than 6 s. Frame loops report the **median and p95** over
10–120 frames. Key suffix = unit and direction: `_ms`/`_s` time, `_mb` memory or file size, `_per_s` rate
(higher is better), `_pct` CPU; anything else is informational.

| Phase | Metrics | Meaning |
| --- | --- | --- |
| Setup | `metal_warmup_ms` | Shader compilation + pipelines (app-launch work, excluded from first-frame numbers) |
| | `document_pixels_mb` | CPU tile + mask memory of the built document |
| First display | `first_viewport_frame_ms` | First offscreen canvas frame on a fresh compositor at fit. It can reuse device-wide caches and present provisional detail. `first_viewport_refined_ms` measures through full detail. Use the real-app probe for a presented frame. |
| | `first_composite_ms` | Full-resolution composite on a fresh compositor |
| Panels | `panel_preview_ms` | Navigator/histogram thumbnail (512 px) from a fresh compositor |
| | `panel_preview_update_median/p95_ms` | The same thumbnail refreshed after a small edit (warm compositor) |
| Painting | `stroke_total_ms`, `stroke_events_per_s` | A 240-event, 200 px soft brush stroke through the real brush tool, with a full composite every 2 events |
| | `paint_frame_composite_median/p95_ms` | Those full composites |
| | `viewport_fit/100pct_paint_frame_median/p95_ms` | Canvas frames with a dab-sized dirty rect at fit and at 100% — **the painting frame budget** |
| Viewing | `zoom_change_frame_*`, `pan_<fit/100pct/300pct>_frame_*`, `pan_zoom_frame_*` | Fit → 100% → 300% with 80 pt pans at each zoom, no document change |
| Live drags | `adjustment_drag_viewport_frame_*` | Hue/Saturation slider drag, one canvas frame per step |
| | `adjustment_drag_frame_median/p95_ms` | The same drag through a full-resolution composite |
| | `opacity_drag_frame_*`, `visibility_toggle_frame_*` | Opacity slider / eye icon on a big layer (the first group, else the paint layer) |
| Edits | `gaussian_blur_r20_ms` | Filter ▸ Gaussian Blur (20 px) on the paint layer |
| | `filter_preview_gaussian/unsharp_*` | A filter dialog's live preview on a selection (middle quarter): re-filter + canvas frame per slider step |
| | `merge_down_ms` (+ `_frame_ms`) | Layer ▸ Merge Down of two paint layers, and the frame after |
| | `transform_commit_ms` (+ `_frame_ms`) | Free Transform commit (rotate 12°, scale 115%, bicubic) via `ImageOps.transform` |
| | `flatten_image_ms`, `undo_big_ms`, `redo_big_ms` (+ `_frame_ms`) | Image ▸ Flatten, then undo/redo it and draw the result |
| Files | `save_chroma_ms`, `open_chroma_ms`, `save_psd_ms` (includes compositing), `open_psd_ms`, `*_file_mb` | In-process, warm file cache |
| | `flatten_export_ms`, `export_png_ms`, `export_png_total_ms` | The first measures producing and consuming all composite bands. PNG time excludes composite setup and waits for bands. Total time includes both. |
| Fresh open | `fresh_open_<chroma/psd>_read_ms`, `_first_frame_ms`, `_to_first_frame_ms` | New process: read the saved file, then its first canvas frame |
| | `_pixels_mb`, `_footprint_mb`, `_overhead_mb` | Document pixel memory, process growth after the first frame, and the difference (caches, textures, slack) — **"footprint after open ≤ CPU tiles + 250 MB"** |
| History | `history_10_strokes_mb`, `history_50_strokes_mb` | Footprint growth across 10 / 50 short strokes (noisy: includes cache churn) |
| | `history_retained_mb`, `history_entries` | Exact pixel memory undo history keeps beyond the current document (shared tiles counted once) |
| Memory | `after_<phase>_footprint_mb`, `end_footprint_mb`, `peak_footprint_mb` | Process physical footprint growth since start (includes GPU allocations) |
| Real app | `app_settle_s`, `app_footprint_mb`, `app_idle_cpu_mean/max_pct`, `app_idle_footprint_mb` | `--app`: a fresh release app with the complex document, 30 s idle |

## How the gate decides

Each metric of each config gets one status:

| Status | Meaning | Fails? |
| --- | --- | --- |
| ok | Within budget and within the regression threshold of the baseline | no |
| ▼ improved | Better than baseline beyond the threshold — consider `--update-baseline` | no |
| • new | No baseline value yet | no |
| ◦ known failing | Over a budget that is marked `known_failing` (tracked work) and **not** worse than baseline | no |
| ★ fixed | Marked `known_failing` but now within budget — remove the mark so it can't silently slip back | no |
| ✖ REGRESSED | Worse than baseline beyond the threshold (also applies to known-failing metrics) | **yes** |
| ✖ OVER BUDGET | Over a cap that isn't marked known failing | **yes** |
| ✖ MISSING | In the baseline or budgets but not reported (a scenario broke or a key was renamed) | **yes** |

**Regression threshold** (`budgets.json` → `regression`): worse by more than `max(pct × |baseline|, floor)`.
Defaults: 10% for times, memory and rates, 25% for p95/max tails and CPU; floors 1 ms, 0.05 s, 32 MB,
1% CPU so sub-millisecond and small-memory metrics don't flap. Per-metric `overrides` loosen known-noisy
ones (footprint deltas, shader warm-up).

On an ordinary gate failure, `bench.sh` brings failing RGB configs up to three runs and judges the **median across
runs**. Confirmation skips app smoke measurements and is disabled by `--no-confirm` or `--update-baseline`.

**Different machine**: when the run's model/chip differs from the baseline's, regressions are shown but
don't fail (budget caps still apply). Record a baseline per machine.

## Kinds of comparison

A performance report says which of these it is:

| Kind | Answers |
| --- | --- |
| Against the accepted baseline (what `scripts/bench.sh` does) | Is this commit slower than what was last accepted? This is the gate. |
| Paired comparison (`scripts/bench-ab.sh`) with a base-vs-base control | Did this change move anything beyond the noise measured during the run? |
| Mode-specific measurement | Color paths outside the default RGB gate, including the opt-in cases below. |

A change can pass its matched control and still fail the gate, when its base had already drifted from the
accepted baseline. The gate verdict comes from the accepted-baseline comparison and budget checks. Its six
default configurations cover RGB8 and RGB16. Run the opt-in color cases separately under
`scripts/bench-lock.sh` with `swift test -c release -Xswiftc -enable-testing`.

- `GrayProfileBenchmark` covers profile presentation and 8-bit Grayscale paint, fill and native file
  operations. See [Running it](#running-it).
- With `CHROMA_INK_PROBE=1`, `CMYKCanvasTests.integratedDisplayTimings` reports the first offscreen frame
  time plus p50 and p95 redraw times for CMYK8 and CMYK16 at each zoom (20% and 100%). The redraw timer
  starts after each small ink edit. See [CMYKCanvasTests.swift](../Tests/ChromaRenderTests/CMYKCanvasTests.swift).
- With the same flag, `ICCConversionTimingTests.layeredProfileConversions` reports layered CMYK→RGB,
  RGB→CMYK and CMYK→CMYK conversion times at both ink depths when the U.S. Web Coated (SWOP) v2 profile
  is installed. See [ICCConversionTimingTests.swift](../Tests/ChromaCoreTests/ICCConversionTimingTests.swift).
- With `CHROMA_LAB_TIMING=1`, `LabReadoutTests.labReadoutTiming` reports median and p95 for the warmed
  `SamplerReading.pointerLab` path, including sampling, conversion and formatting, by bit depth for
  RGB, Grayscale, Lab and CMYK. See [LabReadoutTests.swift](../Tests/ChromaIntegrationTests/LabReadoutTests.swift).

## Reading the report

The report (printed and saved as `results/<date>-<sha>.md`) has: commit, machine, conditions; a summary
row per config with status counts and the gate verdict; a **headline table** (key metrics × configs,
`value / budget`); then one table per config with every metric in run order: value, baseline, Δ%,
budget and status.

## Updating the baseline

Run `scripts/bench.sh --update-baseline` on the reference machine (on power) when a change is
*meant* to move numbers — a speedup, or an accepted cost for a feature — and commit `baseline.json` with
that change, saying why in the commit message. It only replaces the configs that ran; a run on a different
machine starts the baseline over. Don't update it to make a regression go away.

The gate compares against each value stored in `baseline.json`.

## Budgets

`caps` holds absolute limits per `<size>/<format>`: `{"max": N}` (or `{"min": N}` for rates), a `source`,
and optionally `known_failing` with what tracks the fix.

- **Goals** (complex project, M1 Pro): canvas paint frame ≤ 4 ms at fit / ≤ 8 ms at 100%; adjustment
  drag frame ≤ 16 ms; first display ≤ 150 ms (`first_viewport_frame_ms` and
  `fresh_open_chroma_first_frame_ms`); panel preview ≤ 10 ms (cold `panel_preview_ms` and warm
  `panel_preview_update_median_ms`); save `.chroma` ≤ 1.2 s; open ≤ 0.4 s (`open_chroma_ms`,
  `fresh_open_chroma_read_ms`); save PSD ≤ 2 s; footprint after open ≤ CPU tiles + 250 MB
  (`fresh_open_chroma_overhead_mb`). Frame budgets apply to the canvas path (`renderViewportFrame`), not the
  legacy full-resolution composite. 16-bit gets the same frame budgets and 2× the file budgets.
- **Derived caps** for metrics without a goal also bound cumulative drift across baseline updates.
  The gate reads the limits stored in `caps`.

## Numbers are machine-specific

Every results file records the machine (model, chip, memory, macOS), git SHA, branch, build flags, repeats,
load average and power source. The committed baseline and goals are for a **MacBookPro18,3 (Apple
M1 Pro, 16 GB)**. Compare numbers only within one machine.

## Adding a metric

Print it from a benchmark with `Bench.report("name_unit", value)` using the suffix conventions above; it
shows up as "new" until the next `--update-baseline`. Keep existing keys stable — renaming one makes the
gate report it missing. Benchmarks use only public API; if one needs a hook that doesn't exist, add it as
public API rather than reaching into internals.
