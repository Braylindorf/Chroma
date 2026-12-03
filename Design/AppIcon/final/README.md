# Chroma app icon

Chroma uses an opaque white glass paint palette with three raised daubs and an open thumb hole on a amber gold (#D97D00) tile.
[The Icon Composer package](Chroma.icon) defines the tile and macOS appearances.

`scripts/bundle.sh release` compiles `Chroma.icon` with `actool` and installs its asset catalog in the app bundle.
The [default preview](default-1024.png) and [64 px icon](default-64.png) are exported with Apple’s `ictool`.

Export a fresh preview from the repository root with Xcode's Icon Composer.

```sh
ictool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$ictool" Design/AppIcon/final/Chroma.icon --export-image \
  --output-file Design/AppIcon/final/default-1024.png --platform macOS \
  --rendition Default --width 1024 --height 1024 --scale 1 --design-generation 26
```
