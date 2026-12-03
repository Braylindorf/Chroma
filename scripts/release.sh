#!/bin/zsh
# Builds Chroma.app for other people: build/Chroma-<version>-arm64.zip and its SHA-256 checksum.
#
#   scripts/release.sh
#   SIGN_IDENTITY="Developer ID Application: …" scripts/release.sh
#
# Without SIGN_IDENTITY the app is ad-hoc signed, and macOS blocks a downloaded copy until the person follows
# the install step in README.md. Nothing is uploaded. build/Chroma.dSYM turns this build's crash reports into
# readable ones: keep it with the release.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "release: $1" >&2; exit 1 }

scripts/bundle.sh release
APP="build/Chroma.app"
BIN="$APP/Contents/MacOS/Chroma"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
ARCH="$(lipo -archs "$BIN")"
[[ "$ARCH" == arm64 ]] || die "expected an arm64 app, got: $ARCH"
[[ -f "$APP/Contents/Resources/ChromaShaders.metallib" ]] \
    || die "the shaders weren't compiled. Install the Metal Toolchain: xcodebuild -downloadComponent MetalToolchain"
[[ -f "$APP/Contents/Resources/Chroma.icns" ]] || die "the app icon is missing"
for file in LICENSE NOTICE Chroma_ChromaUI.bundle; do
    [[ -e "$APP/Contents/Resources/$file" ]] || die "$file is missing from the app"
done

# The debug symbols name every source file by its full path on this Mac, so they leave the app.
rm -rf build/Chroma.dSYM
dsymutil "$BIN" -o build/Chroma.dSYM
strip -S -x "$BIN"
xattr -cr "$APP"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
    codesign --force --sign - "$APP"
fi
# A path from this Mac also means the app looks for something only this Mac has.
if grep -rqaF -e "$HOME" -e "$PWD" "$APP"; then die "the app contains paths from this Mac"; fi

NAME="Chroma-$VERSION-$ARCH.zip"
rm -f "build/$NAME" "build/$NAME.sha256"
ditto -c -k --norsrc --keepParent "$APP" "build/$NAME"
(cd build && shasum -a 256 "$NAME" > "$NAME.sha256")

# The archive must unpack to an app that still verifies.
CHECK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-release.XXXXXX")"
trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "build/$NAME" "$CHECK"
codesign --verify --deep --strict "$CHECK/Chroma.app"
echo "Built build/$NAME ($(du -h "build/$NAME" | cut -f1 | tr -d ' '))"
cat "build/$NAME.sha256"
