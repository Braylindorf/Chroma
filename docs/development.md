# Developing Chroma

Chroma is an Apple silicon–native image editor for macOS 26+ built on our own engine: tiled pixel storage, a Metal
compositor and filters, a brush engine and our own file formats. It is a Swift 6 package (tools 6.2) using SwiftUI,
AppKit and Metal. **Apple frameworks and [PrismColor](https://github.com/Braylindorf/PrismColor) only; no third-party
packages.** Apple's accelerated frameworks (ColorSync, Accelerate, ImageIO, Core Image) are welcome.

## Read before you edit

| If you are changing… | Read first |
| --- | --- |
| Pixels, tiles, masks, selections, color modes, bit depth, CMYK, ICC | [Pixels and color](architecture/pixels-and-color.md) |
| Tools, gestures, brush workers, commits, undo, previews, any command that edits the document | [Editing](architecture/editing.md) |
| Canvas drawing, compositor, caches, Metal, shaders, filters, layer effects, export bands | [Rendering](architecture/rendering.md) |
| Open, save, export, `.chroma`, PSD/PSB, TIFF, ImageIO, anything persisted in a file | [Files](architecture/files.md) |
| Windows, menus, panels, dialogs, observation, preferences, the Aurora design system | [Interface](architecture/ui.md) |
| Tests, benchmarks, probes, scripts, `CHROMA_*` variables | [Testing and diagnostics](testing-and-diagnostics.md), [Benchmarks](../Benchmarks/README.md) |

## Find the code

```
ChromaApp → ChromaUI → { ChromaRender, ChromaTools, ChromaIO } → ChromaCore      (ChromaUI also imports ChromaCore)
ChromaCore, ChromaIO, ChromaRender, ChromaUI → PrismColorCore, PrismColorApple    (+ PrismColorMetal in ChromaRender, + PrismColorCatalog in ChromaUI)
```

| Module | Holds | Folders |
| --- | --- | --- |
| `ChromaCore` | The value-typed model and storage: `Document`, `Layer`/`LayerContent`, `TiledSurface`, `PixelBuffer`, `CMYKRaster`, `Selection`, `History`, `Viewport`, `ColorMode`, `LayerStyle`, blend/adjustment/filter math | `Model` `Pixels` `CMYK` `Selection` `History` `Blending` `Adjustments` `Filters` `Export` `Foundation` |
| `ChromaRender` | Metal: `MetalContext`, `Compositor`, `CanvasRenderer`, `FilterEngine`; shader sources as Swift strings | `Canvas` `Compositor` `Metal` `CMYK` `Filters` `Export` `Shaders` |
| `ChromaTools` | `Tool` and `ToolContext`, every tool, reusable pixel/selection/image operations | `Core` `Paint` `Selection` `Vector` `Path` `Annotation` `Artboard` `ContentAware` `Ops` |
| `ChromaIO` | `DocumentIO` in front of flat files named by prefix: `Native*`, `PSD*`, `Raster*`, `TIFF*` | — |
| `ChromaUI` | `AppModel` (app-wide), `EditorSession` (one per document, implements `ToolContext`), everything on screen; main-actor by default | `App` `Session` `Canvas` `Workspace` `Panels` `Dialogs` `Components` `TextEditing` `Theme` |
| `ChromaApp` | The executable's entry point (one file) | — |

A file marked `// CONTRACT` is an interface other modules or folders build on: keep its signatures and persisted values,
and add freely.

Tests mirror the modules (`Tests/Chroma*Tests`); all but `ChromaToolsTests` also link `PrismColorCatalog`. Five more targets drive the real `EditorSession` through `App/Commands/`, session extensions and the engine, one per area: `ChromaInterfaceTests`, `ChromaGeometryTests`, `ChromaPaintingTests`, `ChromaDocumentTests` and `ChromaIntegrationTests`. They share the helpers in `Tests/ChromaTestSupport`. See [Which target](testing-and-diagnostics.md#which-target).

## Rules that are easy to break

1. **Know which pixels you hold.** Read each raster’s storage format. RGBA8 and RGBA16U tiles hold straight-alpha color,
   RGBA16F and RGBA32F hold premultiplied color, and native CMYK raster layers use
   `LayerContent.inks` (interleaved integer inks plus separate alpha, including ink under zero alpha).
   `PixelBuffer` (premultiplied RGBA Float16) is the working buffer for drawing and interchange, not the
   storage: pushing 32-bit or CMYK data through it loses precision or the plates. `RGBA` is straight alpha.
2. **Coordinates.** Document space: origin top-left, y down, document pixels. View space: points, y down. Convert
   with `Viewport`. `Document.selection == nil` means no restriction; in masks 255 = selected / revealed.
3. **Mutate in place.** Use `Document.updateLayer(id) { … }` with `Layer.withPixels` / `withRaster` /
   `withInks`. Never pattern-match a raster out, edit it and assign it back: that copies every existing tile
   you write. Tiles are copy-on-write and shared with history and the GPU, so write only through the mutating
   API (it bumps `Tile.version`), and call `LayerMask.touch()` after editing a mask buffer. Caches key on these.
4. **One finished user action is one history step, and commands wait for tools.** A tool edits `ctx.document`
   live and calls `ctx.commit("Action Name")` once. An undoable edit normally goes through
   `EditorSession.perform`, which first resolves pending tool state (`endPendingToolEdits`): a brush can still
   be rasterizing after mouse-up, and Move and Free Transform can hold snapshots. Resolve pending edits before
   taking a command or save snapshot. Display previews may read live edits. Never write a stale snapshot back.
5. **Extend the existing pipeline.** A new mode, depth or tool variant goes through the same commit, worker
   and display path as RGB, so every mode gets the same ordering, undo and display guarantees.
6. **Gate a capability at every layer.** When a mode cannot do something (today: much of CMYK), the UI disables
   it with a reason, dispatch refuses it and the engine rejects it. Add or lift a gate at all three together.
7. **Keep event-rate state out of SwiftUI.** `EditorSession.document` is not observed. A view `body` never reads
   `session.document`; it reads the narrowest observable that answers its question (table in Interface).
   AppKit and the Metal canvas handle per-event pointer, paint and pan feedback.
8. **Persisted values are permanent.** Raw values, `BlendMode.shaderIndex`, `.chroma` manifest fields and
   `UserDefaults` keys keep their names and numbers, and old files keep opening. Add; don't rename.
9. **A Swift build does not compile the shaders.** Metal sources are Swift strings joined in
   `ShaderSources.complete`. After any shader change run `swift test --test-product ChromaRenderTests`.

## Build and verify

You need macOS 26 or later and Xcode 26 or later. Without network access, see [offline builds](testing-and-diagnostics.md#offline-builds).

| What | Command |
| --- | --- |
| Build | `swift build` (one module: `swift build --target ChromaRender`; release: `swift build -c release --product Chroma`) |
| Test | `swift test` (one target: `swift test --test-product ChromaToolsTests`; add `--filter <suite>` for one suite. `--filter` alone builds every target) |
| Both display backends | Run `ChromaRenderTests` and `CanvasPresentationTests` on the default and with `CHROMA_METAL_BACKEND=legacy`. See [Rendering](architecture/rendering.md#shaders-and-backend-checks). |
| Run the app | `scripts/bundle.sh && open build/Chroma.app` (release; it replaces `build/Chroma.app`) |
| Performance | `scripts/bench-ab.sh <base-revision>` to measure a change in pairs; `scripts/bench.sh` for the recorded-baseline gate |
| Real-app probe | `scripts/probe.sh <out-dir> <label> CHROMA_PROBE_ONLY=stroke,ants` |
| Any other timing | `scripts/bench-lock.sh <command…>` (one measurement at a time across all worktrees) |

Run `swift build` and `swift test` before calling a change done. Time pixel work in release builds only.

## Performance requirements

Performance on demanding projects is the reason Chroma is native. A regression is a bug.

- **Goals** on the 6000×4000, 31-layer M1 Pro fixture include median paint frames ≤ 4 ms at fit and
  ≤ 8 ms at 100%, median adjustment drag ≤ 16 ms, first viewport frame ≤ 150 ms and main thread ≤ 1 ms per
  input event (gated as the brush median). Native save caps are 1.2 s at RGB8 and 2.4 s at RGB16. See
  [budgets](../Benchmarks/budgets.json). Target near-zero idle CPU without a selection; probe ants separately.
- **Design for it.** Scale with what is on screen (viewport and level of detail), not with document size. Share
  memory between CPU and GPU. Bound parallelism and memory. Keep GPU waits and disk work off the input path.
- **Measure it.** Any change to rendering, pixel storage, tool hot paths, file IO or observation is measured
  against the untouched base on the same machine, and the report names the configurations run. The machine is
  always busy: never wait for quiet; compare in interleaved pairs ([Measuring](testing-and-diagnostics.md#measuring)).
- **The gate.** `scripts/bench.sh` checks regressions, budget caps and missing metrics; see
  [how the gate decides](../Benchmarks/README.md#how-the-gate-decides). The baseline changes only for an
  explained and accepted change.

## Interface and style

- The design system is Aurora, applied through `Theme` (SwiftUI) and `Theme.NS` (AppKit) tokens: no
  literal colors, type sizes or durations in chrome. See [Interface](architecture/ui.md#aurora-on-macos)
  for icons, controls and layout.
- Swift API Design Guidelines. Small files by feature. Doc comments on public API. No force-unwraps on user
  data or file input. Prefer `throws` with a clear message over silent failure.
- Use the engine that already does the job (PrismColor, Metal, Accelerate, ImageIO, tiled CPU loops), keep native precision, and keep hot pixel loops in `withUnsafe(Mutable)BufferPointer`.

## Release

1. Set `CFBundleShortVersionString` and raise `CFBundleVersion` in [Info.plist](../Resources/Info.plist).
2. Run `swift test`, then `scripts/release.sh`. It builds the app, checks it and writes
   `build/Chroma-<version>-arm64.zip` and its SHA-256. The app is ad-hoc signed unless `SIGN_IDENTITY` names a
   certificate, so people who download it need the step in the [README](../README.md#install).
3. Unzip the archive somewhere else, open that copy and try it.
4. Tag the commit `v<version>` and attach both files to a GitHub release. A released tag never moves.

## Keep the docs current

1. **Same change.** Update the owning guide when a contract changes, including module boundaries, persisted formats,
   supported operations, commands and flags, threading, observation and verification. Correct other affected references.
2. **One home per fact.** Project-wide rules, the map and verification entry points live here. Subsystem details live in
   their guides, and metric definitions in `Benchmarks/README.md`. Link to the details from summaries.
3. **Anchor claims.** Name files and symbols without line numbers. Fix Markdown and comment references when moving or
   renaming code.
4. **Only what helps someone change the code.** Keep passages that explain how the code works, where to find it, or how to
   change and verify it. Remove anything else.
5. **The present only.** Document current behavior, compatibility requirements and operating limits. Change history lives
   in git; individual measurements stay in local run reports.
6. **Give a rule's reason, not its origin.** A constraint says what breaks if it is ignored.
