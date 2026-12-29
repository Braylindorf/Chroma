# Testing and diagnostics

Read this before adding a test, running a measurement, or adding a script flag or `CHROMA_*` variable. What the
benchmark metrics mean, how the gate decides and how to rebaseline are in
[Benchmarks/README.md](../Benchmarks/README.md).

Every test uses Swift Testing (`import Testing`, `@Test`, `#expect`). There is no XCTest and no separate UI-test
target. `Package.swift` is the authority on targets.

## Offline builds

Without network access, point SwiftPM at a local clone from the worktree root before
resolving. The clone must have the pinned tag.

```sh
swift package config set-mirror --original https://github.com/Braylindorf/PrismColor --mirror file:///absolute/path/to/PrismColor
```

## Checkout-local SwiftPM caches

If shared cache directories are read-only, give the Clang cache and SwiftPM state paths within this worktree.

```sh
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
swift build --manifest-cache local --disable-dependency-cache \
  --cache-path .build/swiftpm-cache --config-path .build/swiftpm-config \
  --security-path .build/swiftpm-security
```

Use the same flags with `swift package resolve` and `swift test`. The mirror configured by
`swift package config set-mirror` stays in `.swiftpm/configuration/mirrors.json`, which is ignored.
`Package.resolved` carries the canonical GitHub URL. On a runner that disallows nested sandboxes,
SwiftPM may also need `--disable-sandbox` to evaluate the package manifest. If the default build
service fails inside the runner, use `--build-system native -Xswiftc -disable-sandbox` for build
and test. Access to platform tools and the GPU still depends on the runner. For scripts that invoke `swift` themselves, a local
`swift` wrapper on `PATH` can pass these flags to `/usr/bin/swift`.

## Gradient Fill rendering benchmark

Build the release test bundle with `swift build -c release --build-tests --jobs 2 -Xswiftc -enable-testing`.
Run `scripts/bench-lock.sh env CHROMA_BENCH_GRADIENT_FILL=1 swift test -c release --skip-build --jobs 2 --filter gradientFillPairedPanAndBrush`.
Each `GRADIENT_PAIR` row reports the pair index followed by the solid and gradient pan medians and
the solid and gradient brush-frame medians in milliseconds. Both use a 6000 × 4000 RGB8 canvas,
the same viewport, and the same brush gesture.

`--filter FillSliderDrag` with the same setting drags the Scale slider of a Gradient Fill and of a Pattern Fill in
Properties on a 1-megapixel and a 12-megapixel document. Each `GRADIENT_DRAG` and `PATTERN_DRAG` row reports the canvas size, then the median and 95th percentile of the main
thread's time per event and the median viewport frame, in milliseconds. `--filter patternOverlaySliderDrag` drags Scale
in the Layer Style dialog on a 12-megapixel layer, in turns for Gradient Overlay and for Pattern Overlay with a 1-megapixel
pattern. Its `OVERLAY_DRAG` rows report the effect, then the same three times.

## PSD and Lab files

`PSDCorpusTests` runs when `Local/psd-corpus` exists in the checkout, or when `CHROMA_PSD_CORPUS` names that directory from another checkout.
It opens the source files through `DocumentIO.read`, compares flat integer samples with ImageIO,
and checks editable PSD channels with a separate PSD/PSB parser after export.

`LabFileTests` and `LabReadoutTests` read optional Lab fixtures from `Local/psd-lab` or the
`psd-lab` directory beside `CHROMA_PSD_CORPUS`. Use
`scripts/bench-lock.sh env CHROMA_LAB_TIMING=1 swift test -c release -Xswiftc -enable-testing --filter labReadoutTiming`
to measure Lab conversion and formatting at the Info pointer.

## Continuous integration

CI builds the tests once on one Mac, caching `.build` (debug tests) and `.build-release` (the release app) in
separate scratch paths so debug and release builds never invalidate each other's incremental state, alongside
precompiled shaders. `scripts/ci-cache-mtimes.py` restores timestamps of byte-identical inputs so SwiftPM compiles
incrementally. While the release app compiles, it shares the machine with one test shard; once packaging finishes, up
to three shards run in parallel. To reproduce CI locally, run the following in a clean checkout. The app build replaces
`build/Chroma.app`.

```sh
(
  export CHROMA_FAST_TESTS=1
  export CHROMA_BUNDLE_SCRATCH_PATH=.build-release
  scripts/compile-shaders.sh .build/chroma-shaders &&
    swift build --build-tests --disable-index-store -Xswiftc -gline-tables-only &&
    CHROMA_SHADERS_DIR="$PWD/.build/chroma-shaders" scripts/ci-test.sh
)
```

- **Build settings.** `CHROMA_FAST_TESTS=1` optimizes pixel loops in `ChromaCore`, `ChromaIO`, `ChromaRender` and
  `ChromaTools` in debug builds. Assertions and `#if DEBUG` stay on. The CI build skips indexing and keeps line
  information for backtraces. Switching settings recompiles affected modules.
- **Shader library reuse.** `scripts/compile-shaders.sh` precompiles `ShaderSources.complete` once into
  `.build/chroma-shaders` and hashes the shader Swift inputs plus Metal toolchain version (`ChromaShaders.inputs.sha256`)
  so cache hits skip both the Swift generator and Metal compilation. Setting
  `CHROMA_SHADERS_DIR` lets both the test processes and `scripts/bundle.sh` load that verified library instead of
  compiling Metal sources repeatedly. `MetalContext` also caches the loaded `MTLLibrary` per device and source digest
  within each process.
- **Run selected parts** with `scripts/ci-test.sh unit-core geometry-A-P` after building. The parts are the unit targets
  (`unit-core`, `unit-render`, `unit-tools`, `unit-io`), `document`, `integration`, and larger targets divided by the first
  letter of the suite: `interface-A-D`, `interface-E-N`, `interface-O-R`, `interface-rest`, `geometry-A-P`,
  `geometry-rest`, `painting-A-G` and `painting-rest`. A new test target needs a part; `scripts/check-ci-test.sh` fails
  without one. Parts launch directly through `swiftpm-testing-helper` when available to skip SwiftPM startup.
  Within `document`, `unit-render` and `interface-E-N`, tests run one at a time. This keeps simulated
  disk stalls from occupying all Swift workers and lets the main actor deliver canvas frames and
  field previews. The parts can still overlap, and each test exercises its own concurrent operations.
  Each part must report a successful, nonempty run for its target.
  `app` runs `scripts/bundle.sh`. The GitHub job summary lists elapsed seconds for each part. The test processes
  bypass the SwiftPM lock to read the built debug tests while the app builds in release. Keep other builds out
  of that checkout during the run.
- **Timeouts.** After a minute without output, a separate process submits an empty Metal command buffer.
  A minute without a response stops the run. The retry workflow retries a confirmed GPU timeout or an unavailable
  runner up to three times, provided the run is still current and no other failure was reported.
- **When CI uses a Mac.** Documentation and issue template changes alone skip the Mac. On `main`, CI also looks for
  the exact Git tree in recent successful pull request runs from the same repository. A missing match or an
  unavailable lookup runs the tests. *Run workflow* always runs everything.

## Which target

| Target | Use it for | Start from |
| --- | --- | --- |
| `ChromaCoreTests` | Value semantics, storage-format conversion, copy-on-write and memory, color mode and pixel-aspect invariants, adjustment math, CMYK conversion patches | `PixelFormatTests.swift`, `PixelStoragePipelineTests.swift`, `MemoryTileTests.swift`, `ICCConversionParityTests.swift` |
| `ChromaToolsTests` | One tool or operation with controlled input, through a small mock `ToolContext` | `PaintTestSupport.swift`, `SelectionTestSupport.swift`, `VectorTestSupport.swift` |
| `ChromaRenderTests` | Shader compilation, CPU/GPU parity, incremental against fresh frames, level of detail, layer-effect chunk seams, Float32, native-ink display accuracy, Metal 4 against the classic queue | `ChromaRenderTests.swift` (the shader smoke test), `Metal4ParityTests.swift`, `CMYKDisplayTests.swift`, `ICCDisplayParityTests.swift` |
| `ChromaIOTests` | Round trips, old `.chroma` versions, corrupt input, PSD containers and plates, TIFF, banded export | `NativeDocumentTests.swift`, `NativeV12Tests.swift`, `CMYKPSDPlateTests.swift` |
| `ChromaInterfaceTests` | Panels, the dock, dialogs, menus, shortcuts, the options bar, Settings, the start window, accessibility and UI snapshots | `PropertiesPanelTests.swift`, `OptionsBarAgreementTests.swift` |
| `ChromaGeometryTests` | Shapes, paths, vector masks, type, Move, Free Transform, Warp, artboards and annotations | `PathWorkflowTests.swift`, `ArtboardWorkflowTests.swift` |
| `ChromaPaintingTests` | Brushes, fills, gradients, patterns, adjustments, selections, masks, the canvas and layer commands | `BrushWorkflowTests.swift`, `SelectionToolInterleavingTests.swift` |
| `ChromaDocumentTests` | Opening, saving, exporting and printing, color modes and profiles, exact 16-bit and Float32 storage, native CMYK | `FileRoundTripRegressionTests.swift`, `ColorModeWorkflowTests.swift` |
| `ChromaIntegrationTests` | Workflows that cross those areas, the tool harnesses, adversarial suites, the resource gate and integration benchmarks | `EditingWorkflowTests.swift` |

The last five drive the real `EditorSession` with real tools, engines, file formats and AppKit views. After a change in
`ChromaUI`, build and run only the one that covers it, and the others before the change is done:

```sh
scripts/build-lock.sh swift build --product ChromaGeometryTests
swift test --skip-build --test-product ChromaGeometryTests --filter PathWorkflowTests
```

A filter that matches nothing still succeeds, so check that the summary counts the tests you meant to run.
`ChromaTestSupport` is a regular target with the helpers they share, such as `HostedPanel`, `eventually` and
`TestDefaults`. Import it with `@testable`. A change there recompiles all five, so keep a helper that one area uses in
that area's target. It must hold no tests: they would run again in every target that links it.

Rules of thumb:

- **A new workflow test** builds a small deterministic `Document`, makes a local `AppModel` and
  `EditorSession`, drives the normal tool or command, and asserts the final pixels or model **and** undo/redo
  (or save/open). These targets import `ChromaUI` with `@testable`.
- **A tool that holds state across events** also gets an interleaving test: a command run mid-gesture and
  while the tool is pending. Use the harnesses below rather than a new one.
- **An encoder and its decoder can share a mistake.** For a file format, assert bytes or use an independently
  written reader (`CMYKPSDPlateTests` reads PSD blocks without Chroma's decoder).
- **Preferences in tests** go through `TestDefaults.make(_:)`, never `UserDefaults.standard`.
- **Find interface elements with `first` or `contains`.** `HostedPanel.elements` and `AccessibilityTree` ask SwiftUI about
  each node as they reach it. For a bounded layout wait, use `settleView` so queries stop when the view is ready.
  A Swift `for … where` loop rechecks the condition on every remaining iteration.
- **A session test is headless.** It proves behavior and main-thread cost, not on-screen latency; that needs
  the real-app probe.
- Metal 4 parity tests skip on unsupported GPUs. Run the render and canvas presentation suites on both backends
  using the commands in [Rendering](architecture/rendering.md#shaders-and-backend-checks).

## The tool harnesses

Two independent harnesses drive every built `ToolID` through a real session the way `CanvasNSView` routes input.
Both enumerate `ToolID.built`, so a new tool is covered once it has a gesture in their support files.
`ToolCatalogTests` checks the palette's slot order, flyout order and shortcuts, and that every tool in
`ToolID.unbuilt` is refused by the palette, the shortcut keys and `EditorSession.setActiveTool`.

| Harness | Files | What it checks |
| --- | --- | --- |
| Torture | `ToolTortureTests.swift`, `ToolTortureSupport.swift`, `ToolTortureKnownIssues.swift` | Each tool on every kind of active layer (with and without a selection, 8- and 16-bit), then with real commands interleaved mid-gesture and while pending: the tool settles, adds the expected history steps, leaves other layers alone, respects locks, masks and the selection, and no command's effect is undone by the tool finishing. |
| Invariant sweep | `ToolInvariantSweepTests.swift`, `ToolInvariantSweepSupport.swift` | The same class of invariants across tools × targets × gestures × interleavings × post-gesture pending modes, written separately so the two do not share blind spots. |

`ContentAwareWorkflowTests` exercises the real Fill, Remove, Patch and Move commit paths, and
`ContentAwareEngineTests` compiles and executes the tool-side Metal kernels, comparing them with the CPU
reference and checking texture continuity and donor exclusion.

A case the torture matrix cannot pass yet is listed in `TortureKnownIssues` with its reason and recorded with
`withKnownIssue`, so the suite stays green. When a fix makes a listed case pass, the suite fails with "known
issue was not recorded": delete the entry in the same change. Add an entry only for a failure that cannot be
fixed in the change that finds it. `ToolTortureTiming` enforces a 1 ms drag p95 budget for every tool.
For Crop, its finish metric times Return with overlay updates. The harness drains submitted work
after timing. The separate `tools_crop_commit_ms` metric in `BenchSelectionTools` measures the
synchronous commit including clipping.

## Measuring

- **One measurement at a time.** `scripts/bench-ab.sh`, `bench.sh`, `bench-app.sh` and `probe.sh` take the machine-wide lock
  themselves. Wrap everything else that produces a number, and a full `swift test` while others measure, in
  `scripts/bench-lock.sh <command…>` (use `env VAR=value …` as the command to pass variables). Builds and
  focused correctness tests do not need it. A filtered benchmark still takes the lock. `scripts/energy.sh`
  does not take the lock; wrap it.
- **Do not wait for a quiet machine.** Builds and other work share it, so load is the normal
  condition and waiting for it to drop stalls everyone. Record the load (`uptime`) with the numbers and make
  the comparison hold under it.
- **Compare in interleaved pairs.** Run `scripts/bench-ab.sh <base-revision>` to attribute a change to
  the working copy. It alternates which side goes first and runs a base-vs-base control alongside the
  comparison to measure the noise. Check the per-pair ratio, fastest latency on each side and resolution
  in the report. See [the decision rule](../Benchmarks/README.md#running-it). Use `scripts/bench.sh` to
  compare to the accepted baseline, which can reveal regressions shared by both revisions.
- **Say which comparison you ran.** A candidate can fail against the accepted `Benchmarks/baseline.json` and
  pass against a matched control built from its own base on the same day, and both are true. Report the
  baseline, the candidate, the configurations and which of the two comparisons it was.
- **Real-app probes need the screen unlocked and the probe window key.** Trust a probe file only if it says
  `key_window=true` and the scenarios you asked for completed; the wrapper's exit status is not enough. With
  the screen locked the window is occluded and the canvas correctly stops presenting. The probe takes keyboard
  focus. Run only the scenarios you need and do not loop probes.
- **Time pixel work in release builds.**
- **Measure the untouched base first**, on the same machine, before measuring the change.
- Different numbers answer different questions: first viewport frame, first frame at full detail,
  fresh-process open, command-handler time and presented-frame latency are separate metrics. Name the one you
  mean.

## Scripts

| Script | Use |
| --- | --- |
| `scripts/bundle.sh [debug\|release]` | Builds `build/Chroma.app` (default release), replacing the existing bundle. Compiles the app icon and precompiles or reuses (`CHROMA_SHADERS_DIR`) the shader library via `scripts/compile-shaders.sh`. |
| `scripts/compile-shaders.sh <out-dir>` | Compiles `ShaderSources.complete` into `ChromaShaders.metallib` and `ChromaShaders.sha256` when the Metal toolchain is installed, skipping work when the manifest already matches. |
| `scripts/ci-cache-mtimes.py <save\|restore> <manifest>` | Saves content hashes and timestamps of build inputs before CI caches `.build`, and restores timestamps of unchanged files after checkout so incremental builds stay warm. |
| `scripts/release.sh` | Builds a release app, strips it, checks it and writes `build/Chroma-<version>-arm64.zip`, its `.sha256` and `build/Chroma.dSYM`. `SIGN_IDENTITY` signs with a certificate instead of ad hoc. See [Release](development.md#release). |
| `scripts/bench.sh` | The performance gate. `--sizes a,b` `--formats a,b` `--runs N` `--repeats N` `--no-confirm` `--update-baseline` `--app` `--skip-build` `--help`. Default: simple, medium and complex × `rgba8` and `rgba16u`, one process each, failing RGB configurations confirmed up to three runs on ordinary gate runs. Writes `Benchmarks/results/<date>-<sha>.{json,md}`. |
| `scripts/bench-ab.sh <base-revision>` | Interleaved release comparison against the working copy, with a base-vs-base control. Options: `--sizes a,b` `--formats a,b` `--pairs N` `--repeats N` `--scenario resource` `--mirror PATH` `--help`. Writes `Benchmarks/results/ab-*.{json,md}`. |
| `scripts/bench-report.swift` | `collect`, `compare` and `baseline` subcommands behind `bench.sh`; `compare` re-judges a stored result without running anything. |
| `scripts/bench-app.sh <document.chroma> [idle-seconds]` | Idle CPU, footprint and energy of a fresh release app, from a private copy with bundle ID `com.bsuite.chroma.bench`. |
| `scripts/probe.sh <out-dir> [label] [KEY=VALUE …]` | The responsiveness probe in a fresh release app with bundle ID `com.bsuite.chroma.probe`. Writes `<out-dir>/probe-<label>.txt`. |
| `scripts/energy.sh <pid> <seconds> [label]` | CPU energy, core mix and wakeups of one process you own (kernel per-task counters, no sudo). |
| `scripts/bench-lock.sh <command…>` | Runs a command under the machine-wide measurement lock (`/tmp/chroma-bench.lock`). |
| `scripts/build-lock.sh <command…>` | Runs a build under the machine-wide build lock (`/tmp/chroma-build.lock`), so worktrees compile the targets that drive `EditorSession` one at a time. Wrap the build only, then test with `--skip-build`. |
| `scripts/ci-test.sh [part…]` | Runs the built tests in balanced parts and builds the app, as CI does. Up to `CHROMA_TEST_JOBS` parts run at once (default 3; capped to 2 while `app` compiles). After `CHROMA_TEST_SILENCE` seconds without test output (default 300, fixed at 900 for `app`) it lists unfinished tests, samples the process and fails that part. See [Continuous integration](#continuous-integration). |
| `scripts/check-ci-test.sh` | Checks the CI runner with stand-in commands, including partial results, failed processes and silence, and that its parts cover every test target. |

The debug-only shell walkthrough is `CHROMA_SELFTEST=<dir> build/Chroma.app/Contents/MacOS/Chroma` on a bundle
built with `scripts/bundle.sh debug`. It posts synthetic input, so the instance must be yours and frontmost.
In `ShellSelfTest.swift`, the save-error step writes to a valid destination. A successful write shows no
error alert and clears the edited state that the following close-prompt check requires.

## Environment variables

Ordinary runs use the defaults below. A variable marked *presence* is on when set to anything.

### App and renderer

| Variable | Effect |
| --- | --- |
| `CHROMA_APPEARANCE=light\|dark` | Forces the app's appearance over the one in Settings (also the launch argument `-ChromaAppearance light\|dark`). Use it instead of changing system settings. |
| `CHROMA_METAL_BACKEND=legacy` | Draws display frames on the classic queue instead of Metal 4. Any other value leaves the default. |
| `CHROMA_METAL_RESIDENCY=frame` | Metal 4: per-frame residency instead of persistent (also turns display heaps off). |
| `CHROMA_METAL_HEAPS=off` | Metal 4: no heap-backed display caches. |
| `CHROMA_SHADERS_DIR=<dir>` | Directory holding precompiled `ChromaShaders.metallib` and `ChromaShaders.sha256`. Checked by `MetalContext` before the app bundle (verified by SHA-256) and reused by `scripts/bundle.sh`. |
| `CHROMA_TEST_BIN_DIR=<dir>` | Directory holding built `.xctest` bundles for `scripts/ci-test.sh` (used by CI fan-out runners to skip `swift build --show-bin-path`). |
| `CHROMA_BUNDLE_JOBS=<N>` | Caps `swift build --jobs` inside `scripts/bundle.sh` (default `2` when `scripts/ci-test.sh` overlaps `app` with a test shard). |
| `CHROMA_BUNDLE_SCRATCH_PATH=<dir>` | Passes `--scratch-path <dir>` to `swift build` inside `scripts/bundle.sh` (CI sets `.build-release` so release packaging keeps its own incremental build state separate from `.build`). |
| `CHROMA_CANVAS_REDUCED_QUALITY` | `1` forces the reduced-quality preview policy on; any other value forces it off; unset follows thermal state and Low Power Mode. |
| `CHROMA_PAINT_OVERLAP=1` | Opt in to [overlapping drawable acquisition with queued paint](architecture/rendering.md#display-pacing-and-power). Unset by default. Compare with `scripts/probe.sh /tmp/chroma-paint overlap CHROMA_PAINT_OVERLAP=1 CHROMA_PROBE_ONLY=stroke,edges,pan` and the same command with a different label and the flag set to `0`. |
| `CHROMA_SELFTEST=<dir>` | Debug builds: runs the shell walkthrough and logs `PASS`/`FAIL` to `<dir>/selftest.log`. |

### Responsiveness probe (`scripts/probe.sh` passes `KEY=VALUE` arguments through)

The stroke and pan scenarios measure from each batch's latest productive input to the first
matching positive drawable display time. `stroke_latency` covers dragging. The first dab and
release have separate readings. Curve smoothing can leave the newest finalized vertex one
event behind the drag that produced it. A redraw without input counts toward displayed frames
only. `stroke_dropped` and `pan_dropped` count tagged drawables with zero presentation time.
Earlier probe versions measured command submission, so their latency readings are not comparable.

The opt-in `hold` scenario sends one drag and records the 350 ms before release, including any
provisional segment. For endpoint timing use `CHROMA_PROBE_ONLY=edges`. Check for
`edges_committed=24`. Each press stands alone for 120 ms. Twelve strokes lift at the last
drag position after 50 ms, alternating with twelve that move 12 more points on release after
one 120 Hz input interval. `edges_first_dab`, `edges_stationary_release` and `edges_moving_release`
each report `_to_canvas` from the event to its first paint invalidation, `_latency` from
the event to its first matching display, `_dropped` for events with only zero-time callbacks
and `_missing` for events without matching callbacks. An event can share
a batch with later input or leave the displayed pixels unchanged. Neither a later drag nor
a history commit supplies a missing display time.

| Variable | Effect |
| --- | --- |
| `CHROMA_PROBE=<dir>`, `CHROMA_PROBE_LABEL` | Set by the script: output directory and label (default `run`). |
| `CHROMA_PROBE_ONLY=a,b` | Selects `idle`, `hover`, `stroke`, `commits`, `select`, `slider`, `pan`, `zoom`, `ants` or `hud`. The `hold`, `edges`, `snap` and `colors` scenarios run only when named. |
| `CHROMA_PROBE_COLORS=a,b` | Catalog profile IDs for `colors` (default `rgb.1998,rgb.prophoto,gray.gain-20`): one document each with a saturated color painted beside a shape filled with it, holding the Rectangle and Gradient tools while it reports `colors_snap_<id>_<tool>=<window number>` for `screencapture -l`. Compare the chips, wells, picker and gradient preview with the painted canvas in light and dark (`CHROMA_APPEARANCE`). |
| `CHROMA_PROBE_REPEAT=N` | Repeats the scenario set (default 1). |
| `CHROMA_PROBE_BRUSH=<px>` | Brush diameter for `stroke`, `hold` and `edges` (default 80). |
| `CHROMA_PROBE_DELAY`, `CHROMA_PROBE_EARLY_DELAY` | Seconds to wait before the scenarios, or before the document is created (time to attach a profiler). |
| `CHROMA_PROBE_RUNLOOP`, `CHROMA_PROBE_BISECT`, `CHROMA_PROBE_SNAP_LAYERS` | *Presence.* Idle run-loop dump, panel bisection, populated Layers snapshot. `CHROMA_PROBE_SNAP_WAIT` is the snapshot hold in seconds (default 8, also each `colors` hold). |

### Benchmarks (all opt-in; run in release with `-c release -Xswiftc -enable-testing`)

| Variable | Selects |
| --- | --- |
| `CHROMA_BENCH=simple\|medium\|complex` | `ResourceBenchmarks`, the gated suite. `CHROMA_BENCH_FORMAT=rgba8\|rgba16u\|rgba16f` (default `rgba8`), `CHROMA_BENCH_REPEATS` (default 3), `CHROMA_BENCH_OUT=<dir>` copies the saved files, `CHROMA_BENCH_KEEP` (*presence*) keeps the temporary `.chroma`, `CHROMA_BENCH_PREVIEW_PHASES=1` splits preview timing. |
| `CHROMA_BENCH_OPEN=<file>` | `BenchFreshOpen`: read a saved file and draw its first frame in a new process. `CHROMA_BENCH_OPEN_LABEL` names the metric (default: the extension). |
| `CHROMA_BENCH_BRUSH` | `all` or one scenario key: the `BenchBrush` sweep. `1`: `BrushStorageBenchmarks` in `ChromaToolsTests`. |
| `CHROMA_BENCH_MOVE_HOVER` | *Presence.* `BenchMoveHover`: main-thread cost of a canvas pointer move with the Move tool (Auto-Select off, Layer, Group) at fit and 100%, in µs. |
| `CHROMA_BENCH_TOOLS`, `CHROMA_BENCH_PANELS` | *Presence.* `BenchSelectionTools` (per-event cost of selection, crop, type, shape and navigation tools) and `BenchPanels` (main-thread cost of the default dock after commits and selection). |
| `CHROMA_BENCH_SHAPE_RELEASE=1` | `ShapeReleaseBenchmark`: main-thread time of releasing an anchor of a curved shape on a 6000 × 4000 canvas, before and after its preview is drawn, in each storage format. Run under `scripts/bench-lock.sh`. |
| `CHROMA_BENCH_TURN=<layer counts>` | `LayerTurnBenchmark`: how long a turn or a flip of that many 24-megapixel layers keeps the main thread. `1,4` measures one layer in every format, with and without a mask and with a hard selection, and then four layers in the integer formats. `flipH` and `flipV` are the menu commands, `boxFlipH` and `boxFlipV` a size of −100% in an open box. Run in release under `scripts/bench-lock.sh`. |
| `CHROMA_BENCH_CONVERSIONS=1` | `PixelConversionBenchmarks` in `ChromaCoreTests`. |
| `CHROMA_BENCH_GRAY=1` | `GrayProfileBenchmark/paintFillAndNativeFiles`: managed Grayscale paint, fill and native file timings. |
| `CHROMA_LAB_TIMING=1` | `LabReadoutTests/labReadoutTiming`: Lab conversion and formatting at the Info pointer. |
| `CHROMA_BENCH_DISPLAY_PROFILE=<catalog id>` | `GrayProfileBenchmark/profilePresentation`: RGB or gray first-frame, paint and input timings on the complex fixture at `CHROMA_BENCH_FORMAT`. |
| `CHROMA_BENCH_EXACT16_CODEC=1` | `Exact16CodecBenchmark` compares predictors on identical exact tiles. Run under `scripts/bench-lock.sh`. |
| `CHROMA_BENCH_EXACT16=half\|exact` | `Exact16StorageBenchmark` compares display and native file operations on the complex project with `CHROMA_BENCH_FORMAT=rgba16f`. Dirty viewport rectangles exercise paint-sized redraws without changing the source raster. |
| `CHROMA_BENCH_MASK_EFFECTS=1` | `MaskEffectsBenchmark` measures 100% canvas frames during a brush stroke on a 6000 × 4000 layer mask with a 50 px Drop Shadow. Use `plain` for the unstyled mask or `pixels` to paint the styled layer. Run in release under `scripts/bench-lock.sh`. |
| `CHROMA_BENCH_EXACT16_BRUSH=half\|exact` | `Exact16BrushBenchmark` drives the real brush on the complex project with `CHROMA_BENCH_FORMAT=rgba16f`. Run each format in a separate release process under the measurement lock. |
| `CHROMA_BENCH_EXACT16_RESAMPLING=half\|exact` | `Exact16ResamplingBenchmark` uses the complex project with `CHROMA_BENCH_FORMAT=rgba16f`. `CHROMA_BENCH_EXACT16_OPERATION` selects `imageSize`, `transform`, `export`, `text` or `style`. Run each operation and format in a separate release process under the measurement lock. |
| `CHROMA_BENCH_EXACT16_CONVERSION` | Selects `rgb`, `gray`, `ink`, `mask`, `filter`, `adjustment`, `canvas`, `solarize`, `desaturate`, `boxBlur`, `levels`, `flatten`, `mergeDown`, `mergeVisible`, `copyMerged` or `contentAwareFill` in `Exact16ConversionBenchmark`. Run with `CHROMA_BENCH_FORMAT=rgba16f` or `rgba16u` under the measurement lock. |
| `CHROMA_BENCH_EXACT16_RETOUCH` | Selects a brush-based retouch tool by its `ToolID` in `Exact16BrushBenchmark`. Set `CHROMA_BENCH_EXACT16_BRUSH=half` or `exact` and `CHROMA_BENCH_FORMAT=rgba16f`; run each process under the measurement lock. |
| `CHROMA_PLATFORM_BENCH=simple\|medium\|complex` | `BenchPlatform`: selection timings kept out of the gate's footprint numbers. |
| `CHROMA_BENCH_METAL4=simple\|medium\|complex` | `BenchMetal4`. `CHROMA_METAL_PROFILE_PHASE=first\|cold\|opacity` isolates a phase; `CHROMA_BENCH_RESIDENCY=1` records residency timing. |
| `CHROMA_PSD_ZIP_MEMORY=1` | Run `PSDZIPTests/largeChannelFootprint` alone in a fresh release test process to check the peak physical footprint for a large PSD ZIP channel. |
| `CHROMA_IO_BENCH=import\|native\|psd` | `IOPerfBenchmarks`. Pair `native` or `psd` with `CHROMA_BENCH` to override the default simple fixture. `CHROMA_IO_IMAGE=<file>` replaces the import fixture. |
| `CHROMA_MEMORY_CASE=photo\|layers\|white` | `memoryFootprint()` in `MemoryFootprintTests.swift` (`ChromaRenderTests`), one case per process. |
| `CHROMA_INK_PROBE=1` | Native-CMYK display, input, packed document conversion (`ICCConversionTimingTests`), mode conversion and command-latency timing cases across the CMYK suites. `CHROMA_DRAG_TRACE=1` adds a per-thread drag trace to `SemanticCanvasInputTests`. |
| `CHROMA_CONTENT_AWARE_TIMING=100\|400\|1000` | `ContentAwareTimingTests`: released fill latency and process peak footprint for a square hole on a 6000×4000 layer. Run one size per release process under `scripts/bench-lock.sh`. |
| `CHROMA_TORTURE_TIMING=1\|large\|complex` | `ToolTortureTiming` and `ToolInvariantSweepTests/mainThreadEventCostOn4000x3000`: main-thread cost per event for every tool. `CHROMA_TORTURE_TOOLS=a,b` limits the tools; `CHROMA_TORTURE_TIMING_OUT=<file.md>` also writes the table. |
| `CHROMA_BENCH_LOCK`, `CHROMA_BENCH_LOCKED` | Lock-file override, and the marker `bench-lock.sh` sets for nested calls. Do not set `CHROMA_BENCH_LOCKED` by hand: it skips the lock. |

### Builds

| Variable | Effect |
| --- | --- |
| `CHROMA_FAST_TESTS=1` | Optimizes `ChromaCore`, `ChromaIO`, `ChromaRender` and `ChromaTools` in debug builds. See [Continuous integration](#continuous-integration). |
| `CHROMA_BUILD_LOCK`, `CHROMA_BUILD_LOCKED` | Lock-file override, and the marker `build-lock.sh` sets for nested calls. Do not set `CHROMA_BUILD_LOCKED` by hand: it skips the lock. |

### Diagnostics and snapshots

| Variable | Effect |
| --- | --- |
| `CHROMA_PSD_CORPUS=<dir>` | PSD, TIFF and PNG files from another checkout for `PSDCorpusTests`; its sibling `psd-lab` feeds the Lab tests (see [PSD and Lab files](#psd-and-lab-files)). |
| `CHROMA_TORTURE_DUMP=<path-prefix>` | Writes every torture violation, known or not, to `<prefix>.<test>-<tool>.tsv`. |
| `CHROMA_TORTURE_PROFILE` | *Presence.* Prints each torture case's wall time. |
| `CHROMA_PANEL_SNAPSHOTS=<dir>` | PNGs of the dock, Properties, Layer Style, the Paths panel and its dialogs, and overlays in light and dark (`swift test --filter PanelSnapshots`, `PropertiesSnapshots`, `LayerStyleSnapshots`, `PathsPanelSnapshots`, `OverlaySnapshots`). `CHROMA_PANEL_SNAPSHOTS_LABEL` names the dock and Properties files. |
| `CHROMA_START_SNAPSHOTS=<dir>` | Light and dark PNGs of Home at desktop and minimum sizes, an empty library, Templates, Recent, projects and File ▸ New (`--filter StartSnapshots`). |
| `CHROMA_PROFILE_SNAPSHOTS=<dir>` | PNGs of the profile lists, Assign and Convert to Profile, Color Settings and New Document in Grayscale, light and dark (`--filter ProfileSnapshots`). |
| `CHROMA_DOCK_SNAPSHOTS=<dir>` | PNGs from `DockWorkspaceTests` (`--filter dockVisualSnapshots`). |

`MTL_DEBUG_LAYER=1` is Metal's own validation switch, useful with the render tests. Snapshot suites render
into images using AppKit windows and views; delete the PNGs when you are done.

## Adding a benchmark or a diagnostic

- A **gated** metric is printed by a scenario that `ResourceBenchmarks` actually calls, with
  `Bench.report("name_unit", value)`; a file named `Bench*.swift` does nothing by itself. Use production entry
  points and public API, give the key a unit suffix (`_ms`, `_s`, `_mb`, `_per_s`, `_pct`), and never rename an
  existing key: the gate reports a missing key as a failure.
- Profiling hooks and special fixtures that change allocations or timing go in a separately selected suite
  (as `BenchMetal4` and `BenchPanels` are), not in the gate.
- A new variable, flag or opt-in suite is added to the tables above in the same change.
