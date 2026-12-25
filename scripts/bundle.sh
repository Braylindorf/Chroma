#!/bin/zsh
# Builds Chroma.app from the Swift package. Usage: scripts/bundle.sh [debug|release]
set -euo pipefail
SHADERS_OVERRIDE="${CHROMA_SHADERS_DIR:+${CHROMA_SHADERS_DIR:A}}"
SCRATCH_OVERRIDE="${CHROMA_BUNDLE_SCRATCH_PATH:+${CHROMA_BUNDLE_SCRATCH_PATH:A}}"
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
SCRATCH_ARGS=()
if [[ -n "$SCRATCH_OVERRIDE" ]]; then
    SCRATCH_ARGS=(--scratch-path "$SCRATCH_OVERRIDE")
fi
BUILD_ARGS=("${SCRATCH_ARGS[@]}" -c "$CONFIG" --product Chroma)
if [[ -n "${CI:-}" ]]; then
    BUILD_ARGS+=(--disable-index-store)
fi
if [[ -n "${CHROMA_BUNDLE_JOBS:-}" ]]; then
    BUILD_ARGS+=(--jobs "$CHROMA_BUNDLE_JOBS")
fi
swift build "${BUILD_ARGS[@]}"
BIN="$(swift build "${SCRATCH_ARGS[@]}" -c "$CONFIG" --show-bin-path)/Chroma"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/chroma-bundle.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
xcrun actool --compile "$STAGING" --app-icon Chroma --platform macosx \
    --minimum-deployment-target 26.0 --output-partial-info-plist "$STAGING/partial.plist" \
    "$PWD/Design/AppIcon/final/Chroma.icon"

# SwiftPM builds keep using the runtime library. Bundle builds can ship offline-compiled AIR
# when the optional Metal Toolchain is installed. ShaderSources.complete defines the source order.
SHADERS_DIR="${SHADERS_OVERRIDE:-$STAGING}"
scripts/compile-shaders.sh "$SHADERS_DIR"

APP="build/Chroma.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Chroma"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Every copy of the app carries its license and credits.
cp LICENSE NOTICE "$APP/Contents/Resources/"
cp -R "${BIN:h}/Chroma_ChromaUI.bundle" "$APP/Contents/Resources/"
cp "$STAGING/Assets.car" "$APP/Contents/Resources/"
if [[ -f "$SHADERS_DIR/ChromaShaders.metallib" && -f "$SHADERS_DIR/ChromaShaders.sha256" ]]; then
    cp "$SHADERS_DIR/ChromaShaders.metallib" "$SHADERS_DIR/ChromaShaders.sha256" "$APP/Contents/Resources/"
fi
if [[ -f "$STAGING/Chroma.icns" ]]; then
    cp "$STAGING/Chroma.icns" "$APP/Contents/Resources/"
else
    plutil -remove CFBundleIconFile "$APP/Contents/Info.plist"
fi
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"
