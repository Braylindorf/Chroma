#!/bin/zsh
# Builds Chroma.app from the Swift package. Usage: scripts/bundle.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product Chroma
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Chroma"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/chroma-bundle.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
xcrun actool --compile "$STAGING" --app-icon Chroma --platform macosx \
    --minimum-deployment-target 26.0 --output-partial-info-plist "$STAGING/partial.plist" \
    "$PWD/Design/AppIcon/final/Chroma.icon"

# SwiftPM builds keep using the runtime library. Bundle builds can ship offline-compiled AIR
# when the optional Metal Toolchain is installed. ShaderSources.complete defines the source order.
if xcrun metal --version >/dev/null 2>&1 && xcrun metallib --version >/dev/null 2>&1; then
    RENDER="Sources/ChromaRender"
    # The preview shader extension shares a file with the Swift compositor. Extract the extension
    # so the generator can build without importing or linking the compositor and its dependencies.
    sed -n '/^extension ShaderSources {$/,$p' "$RENDER/Compositor/Compositor+Preview.swift" > "$STAGING/PreviewShader.swift"
    cat > "$STAGING/main.swift" <<'SWIFT'
import Foundation
try ShaderSources.complete.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
SWIFT
    swiftc -O "$RENDER"/Shaders/*.swift "$RENDER/Canvas/CanvasRegionShader.swift" \
        "$STAGING/PreviewShader.swift" "$STAGING/main.swift" -o "$STAGING/shader-source"
    "$STAGING/shader-source" "$STAGING/ChromaShaders.metal"
    # Match MetalContext's runtime compile settings.
    xcrun metal -std=metal3.2 -fmetal-math-mode=fast -mmacosx-version-min=26.0 \
        -c "$STAGING/ChromaShaders.metal" -o "$STAGING/ChromaShaders.air"
    xcrun metallib "$STAGING/ChromaShaders.air" -o "$STAGING/ChromaShaders.metallib"
    shasum -a 256 "$STAGING/ChromaShaders.metal" "$STAGING/ChromaShaders.metallib" \
        | cut -d ' ' -f 1 > "$STAGING/ChromaShaders.sha256"
else
    echo "Metal Toolchain unavailable. Chroma will compile shaders at runtime."
fi

APP="build/Chroma.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Chroma"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Every copy of the app carries its license and credits.
cp LICENSE NOTICE "$APP/Contents/Resources/"
cp -R "${BIN:h}/Chroma_ChromaUI.bundle" "$APP/Contents/Resources/"
cp "$STAGING/Assets.car" "$APP/Contents/Resources/"
if [[ -f "$STAGING/ChromaShaders.metallib" ]]; then
    cp "$STAGING/ChromaShaders.metallib" "$STAGING/ChromaShaders.sha256" "$APP/Contents/Resources/"
fi
if [[ -f "$STAGING/Chroma.icns" ]]; then
    cp "$STAGING/Chroma.icns" "$APP/Contents/Resources/"
else
    plutil -remove CFBundleIconFile "$APP/Contents/Info.plist"
fi
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"
