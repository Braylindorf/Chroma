#!/bin/zsh
# Precompiles ShaderSources.complete into <out-dir>/ChromaShaders.metallib and ChromaShaders.sha256.
# Skips the Swift generator and Metal compilation when an existing library matches the current shader inputs.
set -euo pipefail
if (( $# != 1 )) || [[ -z "$1" ]]; then
    echo "Usage: scripts/compile-shaders.sh <out-dir>" >&2
    exit 2
fi

OUT="${1:A}"
cd "$(dirname "$0")/.."

if ! METAL_VERSION="$(xcrun metal --version 2>&1)" || ! xcrun metallib --version >/dev/null 2>&1; then
    echo "Metal Toolchain unavailable. Chroma will compile shaders at runtime."
    exit 0
fi

RENDER="Sources/ChromaRender"
# Fast path: hash the Swift shader inputs and toolchain version before compiling the Swift generator.
INPUTS_SHA="$({
    printf 'METAL %s\n' "$METAL_VERSION"
    for file in "$RENDER"/Shaders/*.swift "$RENDER/Canvas/CanvasRegionShader.swift"; do
        printf 'FILE %s\n' "$file"
        shasum -a 256 "$file"
    done
    printf 'PREVIEW\n'
    sed -n '/^extension ShaderSources {$/,$p' "$RENDER/Compositor/Compositor+Preview.swift" | shasum -a 256
} | shasum -a 256 | cut -d ' ' -f 1)"

if [[ -f "$OUT/ChromaShaders.inputs.sha256" && -f "$OUT/ChromaShaders.sha256" && -f "$OUT/ChromaShaders.metallib" ]]; then
    CACHED_INPUTS_SHA="$(< "$OUT/ChromaShaders.inputs.sha256")"
    HASHES=($(< "$OUT/ChromaShaders.sha256"))
    if [[ "$CACHED_INPUTS_SHA" == "$INPUTS_SHA" ]] && (( ${#HASHES} == 2 )); then
        ACTUAL_LIB_SHA="$(shasum -a 256 "$OUT/ChromaShaders.metallib" | cut -d ' ' -f 1)"
        if [[ "${HASHES[2]}" == "$ACTUAL_LIB_SHA" ]]; then
            echo "Precompiled shaders up to date in $OUT"
            exit 0
        fi
    fi
fi

STAGING="$(mktemp -d "${TMPDIR:-/tmp}/chroma-shaders.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

# The preview shader extension shares a file with the Swift compositor. Extract the extension
# so the generator can build without importing or linking the compositor and its dependencies.
sed -n '/^extension ShaderSources {$/,$p' "$RENDER/Compositor/Compositor+Preview.swift" > "$STAGING/PreviewShader.swift"
cat > "$STAGING/main.swift" <<'SWIFT'
import Foundation
try ShaderSources.complete.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
SWIFT
swiftc "$RENDER"/Shaders/*.swift "$RENDER/Canvas/CanvasRegionShader.swift" \
    "$STAGING/PreviewShader.swift" "$STAGING/main.swift" -o "$STAGING/shader-source"
"$STAGING/shader-source" "$STAGING/ChromaShaders.metal"

SOURCE_SHA="$(shasum -a 256 "$STAGING/ChromaShaders.metal" | cut -d ' ' -f 1)"
if [[ -f "$OUT/ChromaShaders.sha256" && -f "$OUT/ChromaShaders.metallib" ]]; then
    HASHES=($(< "$OUT/ChromaShaders.sha256"))
    if (( ${#HASHES} == 2 )) && [[ "${HASHES[1]}" == "$SOURCE_SHA" ]]; then
        ACTUAL_LIB_SHA="$(shasum -a 256 "$OUT/ChromaShaders.metallib" | cut -d ' ' -f 1)"
        if [[ "${HASHES[2]}" == "$ACTUAL_LIB_SHA" ]]; then
            printf '%s\n' "$INPUTS_SHA" > "$OUT/ChromaShaders.inputs.sha256.tmp.$$"
            mv -f "$OUT/ChromaShaders.inputs.sha256.tmp.$$" "$OUT/ChromaShaders.inputs.sha256"
            echo "Precompiled shaders up to date in $OUT"
            exit 0
        fi
    fi
fi

# Match MetalContext's runtime compile settings.
xcrun metal -std=metal3.2 -fmetal-math-mode=fast -mmacosx-version-min=26.0 \
    -c "$STAGING/ChromaShaders.metal" -o "$STAGING/ChromaShaders.air"
xcrun metallib "$STAGING/ChromaShaders.air" -o "$STAGING/ChromaShaders.metallib"
LIB_SHA="$(shasum -a 256 "$STAGING/ChromaShaders.metallib" | cut -d ' ' -f 1)"

mkdir -p "$OUT"
cp "$STAGING/ChromaShaders.metallib" "$OUT/ChromaShaders.metallib.tmp.$$"
printf '%s\n%s\n' "$SOURCE_SHA" "$LIB_SHA" > "$OUT/ChromaShaders.sha256.tmp.$$"
printf '%s\n' "$INPUTS_SHA" > "$OUT/ChromaShaders.inputs.sha256.tmp.$$"
mv -f "$OUT/ChromaShaders.metallib.tmp.$$" "$OUT/ChromaShaders.metallib"
mv -f "$OUT/ChromaShaders.sha256.tmp.$$" "$OUT/ChromaShaders.sha256"
mv -f "$OUT/ChromaShaders.inputs.sha256.tmp.$$" "$OUT/ChromaShaders.inputs.sha256"
echo "Compiled shaders into $OUT"
