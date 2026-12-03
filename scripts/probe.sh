#!/bin/zsh
# Runs the responsiveness probe (Sources/ChromaUI/App/Performance/ResponsivenessProbe.swift) in a fresh
# release Chroma, under the machine-wide measurement lock.
#
#   scripts/probe.sh <out-dir> [label] [KEY=VALUE …]     e.g. scripts/probe.sh /tmp/p before CHROMA_PROBE_ONLY=stroke,ants
#
# The app runs from a temporary bundle with its own identifier (com.bsuite.chroma.probe) and no document
# types, so it never shares preferences or saved state with a Chroma you are using. Only the PID this
# script starts is ever signalled. Results: <out-dir>/probe-<label>.txt (PROBE lines), also printed.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
[[ "${CHROMA_BENCH_LOCKED:-}" == 1 ]] || exec "$ROOT/scripts/bench-lock.sh" "$0" "$@"
OUT="${1:?usage: scripts/probe.sh <out-dir> [label] [KEY=VALUE …]}"
mkdir -p "$OUT"; OUT="${OUT:A}"
LABEL="${2:-run}"
(( $# >= 2 )) && shift 2 || shift 1
EXTRA=("$@")

BUNDLE_ID="com.bsuite.chroma.probe"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-probe.XXXXXX")"; WORK="${WORK:A}"
APP="$WORK/Chroma Probe.app"
PID=""
cleanup() {
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    kill -TERM "$PID" 2>/dev/null || true
    for _ in {1..50}; do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$PID" 2>/dev/null && kill -KILL "$PID" 2>/dev/null || true
  fi
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$BUNDLE_ID.plist"  # defaults delete leaves an empty plist
  rm -rf "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

FLAGS=(-c release -Xswiftc -enable-testing)
swift build "${FLAGS[@]}" --product Chroma >"$WORK/build.log" 2>&1 || { tail -30 "$WORK/build.log" >&2; exit 1; }
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Chroma"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Chroma"
[[ -d "$(dirname "$BIN")/Chroma_ChromaUI.bundle" ]] && cp -R "$(dirname "$BIN")"/*.bundle "$APP/Contents/Resources/" 2>/dev/null || true
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
for key in CFBundleDocumentTypes UTExportedTypeDeclarations UTImportedTypeDeclarations CFBundleIconFile; do
  plutil -remove "$key" "$APP/Contents/Info.plist" 2>/dev/null || true
done
codesign --force --sign - "$APP" >/dev/null 2>&1

# Wake the display if it slept (declares user activity for 2 s; changes no setting).
caffeinate -u -t 2 >/dev/null 2>&1 || true
env CHROMA_PROBE="$OUT" CHROMA_PROBE_LABEL="$LABEL" "${EXTRA[@]}" \
  "$APP/Contents/MacOS/Chroma" -ApplePersistenceIgnoreState YES >"$WORK/app.log" 2>&1 &
PID=$!
echo "probe: pid $PID ($APP)" >&2
# Keep the display awake for exactly this run (a sleeping display stops frame presentation and makes every
# number meaningless). The assertion ends with the probe process; no setting changes.
caffeinate -d -i -w "$PID" &
START=$SECONDS
# The probe quits itself when done; allow at most 15 minutes.
while kill -0 "$PID" 2>/dev/null && (( SECONDS - START < 900 )); do sleep 1; done
if kill -0 "$PID" 2>/dev/null; then echo "probe: timed out" >&2; exit 1; fi
wait "$PID" 2>/dev/null || true
PID=""
cat "$OUT/probe-$LABEL.txt"
