# Chroma app icon

Chroma uses a ruby-throated hummingbird on a white tile. The [Icon Composer package](Chroma.icon)
frames the eye near the center. The wing, body and beak extend past the tile, leaving white space
above the head and to the right of the throat.

`scripts/bundle.sh release` compiles `Chroma.icon` with `actool` and installs its asset catalog in the app bundle.
The [appearance comparison](compare.png) shows the macOS renditions. The Start window uses a
[256 px default export](../../../Sources/ChromaUI/Resources/AppIcon.png). Refresh it with the previews
whenever the artwork or crop changes.

Export a fresh preview from the repository root with Xcode's Icon Composer.

```sh
ictool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$ictool" Design/AppIcon/final/Chroma.icon --export-image \
  --output-file Design/AppIcon/final/default-1024.png --platform macOS \
  --rendition Default --width 1024 --height 1024 --scale 1 --design-generation 26
```
