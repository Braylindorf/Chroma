<p align="center">
  <img src="Sources/ChromaUI/Resources/AppIcon.png" alt="" width="112" height="112">
</p>

<h1 align="center">Chroma</h1>

<p align="center">
  <strong>A fast, native image editor for Apple silicon Macs.</strong><br>
  Free and open source. No account, no subscription, no network connections.
</p>

<p align="center">
  <a href="https://github.com/Braylindorf/Chroma/releases/latest">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/images/download-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="docs/images/download-light.png">
      <img alt="Download for Mac" src="docs/images/download-light.png" height="52">
    </picture>
  </a>
</p>

<p align="center">
  <sub>macOS 26 or later · Apple silicon · 18 MB</sub>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#files">Files</a> ·
  <a href="#good-to-know">Good to know</a> ·
  <a href="#for-developers">For developers</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/chroma-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/chroma-light.webp">
    <img alt="Chroma editing a 16-bit poster: a glass hummingbird over the word FLIGHT, with the tools on the left and the Properties and Layers panels on the right." src="docs/images/chroma-light.webp" width="100%">
  </picture>
</p>

## What it does

<table>
  <tr>
    <td width="25%"><strong>Layers</strong></td>
    <td>Groups, pixel and vector masks, clipping, blend modes, artboards, color, gradient and pattern fills, 15 kinds of adjustment layer, and effects such as shadows, glows, bevels and strokes.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Painting</strong></td>
    <td>Brushes that respond to pen pressure and tilt, a mixer brush, gradients, patterns and erasers.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Selecting</strong></td>
    <td>Select a subject or an object in one step, or use lassos, wands, a selection brush and Color Range. Refine the edge in Select and Mask.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Retouching</strong></td>
    <td>Remove, Healing, Patch, Clone Stamp, Content-Aware Move and Fill, Dodge, Burn and Red Eye.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Type and shapes</strong></td>
    <td>Text and shapes you can keep editing, and a full set of pen and path tools.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Canvas view</strong></td>
    <td>Pan, zoom or rotate the view while you work. Press Shift-H with the Hand tool selected to switch to Rotate View.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Color</strong></td>
    <td>RGB up to 32 bits per channel, CMYK that paints with the real inks, Lab, Grayscale and Bitmap, all color managed with ICC profiles.</td>
  </tr>
  <tr>
    <td width="25%"><strong>Speed</strong></td>
    <td>The canvas, filters and effects run on the GPU, and Chroma draws only what's on screen, so large documents with many layers stay responsive.</td>
  </tr>
</table>

Everything happens on your Mac, including subject selection.

## Install

1. **[Download the latest release](https://github.com/Braylindorf/Chroma/releases/latest)**, unzip it and drag **Chroma** into your **Applications** folder.
2. **Allow it to open.** Chroma isn't notarized by Apple yet, so macOS blocks it the first time. Open **Terminal**, paste this and press Return:

   ```sh
   xattr -cr /Applications/Chroma.app
   ```

   This removes the mark macOS puts on downloads, from Chroma only.
3. **Open Chroma.**

> [!NOTE]
> **Updating?** Quit Chroma, replace the app in Applications and repeat step 2.

Prefer to compile it yourself? See [Build from source](#build-from-source).

## Files

| Format | Open | Save or export | |
| :--- | :---: | :---: | :--- |
| Chroma (`.chroma`) | ✓ | ✓ | Keeps everything you can edit. |
| PSD and PSB | ✓ | ✓ | Keeps layers, groups, masks, effects, paths and most adjustments. Text and shapes become pixels. |
| PNG, JPEG, HEIC, TIFF, GIF, BMP | ✓ | ✓ | One flat image. From a file with several pictures, open one or all as layers. CMYK JPEGs keep their inks. |
| OpenEXR, Radiance HDR | ✓ | ✓ | One flat image. Keeps values brighter than white. |
| AVIF, WebP | ✓ | If your Mac can write it | One flat image. |
| JPEG XL, JPEG 2000 | ✓ | — | One flat image. |

Save your work as `.chroma`, and export the other formats from it.

## Good to know

- **CMYK has fewer tools.** In a CMYK document you can paint, fill, erase, select, move, copy, paste, place pictures, clip layers and crop on the real inks. Text, shapes, retouching, filters, adjustment layers, effects and changing the image size need RGB, so design in RGB and convert to CMYK at the end.
- **CMYK profiles.** Chroma includes four European press profiles: coated, uncoated, web coated and newspaper. For another press, such as SWOP or GRACoL in the US, choose **Load Profile File…** and pick the file from your printer.
- **Your settings** are in `~/Library/Preferences/com.bsuite.chroma.plist`, and your list of projects is in `~/Library/Application Support/com.bsuite.chroma`. Delete both, and the app, to remove Chroma completely. Your documents stay where you saved them.

Something broken, slow or the wrong color? **[Report a bug](https://github.com/Braylindorf/Chroma/issues/new?template=bug_report.yml)**. For a security problem, see the [security policy](SECURITY.md).

## For developers

Chroma is written in Swift 6 with SwiftUI, AppKit and Metal. Its only dependency is [PrismColor](https://github.com/Braylindorf/PrismColor), the color engine made for it.

### Build from source

You need macOS 26 or later and Xcode 26 or later. An app you build yourself opens without the Terminal step.

```sh
git clone https://github.com/Braylindorf/Chroma.git
cd Chroma
scripts/bundle.sh         # builds build/Chroma.app
open build/Chroma.app
```

Run the tests with `swift test`.

### Learn more

- [Development](docs/development.md): the module map, the rules that are easy to break, testing and releasing
- [Pixels and color](docs/architecture/pixels-and-color.md), [Editing](docs/architecture/editing.md), [Rendering](docs/architecture/rendering.md), [Files](docs/architecture/files.md) and [Interface](docs/architecture/ui.md): how each part works
- [Benchmarks](Benchmarks/README.md): how speed is measured

## Contributing and license

Created by **Braylin**.

Bug reports are welcome. Chroma is a solo project and doesn't accept pull requests, but you're free to fork it under the [Apache License 2.0](LICENSE). Forks and copies must keep the copyright notice and the [NOTICE](NOTICE) file, state what they changed, and not use the Chroma name or icon to suggest endorsement.

The CMYK press profiles are by basICColor GmbH, included unchanged under the [zlib/libpng license](Sources/ChromaUI/Resources/PressProfiles/LICENSE.txt). [NOTICE](NOTICE) lists every credit. Product names belong to their owners and appear only to say which formats Chroma reads.
