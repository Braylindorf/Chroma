#!/bin/zsh
# Real-app smoke benchmark: launches a fresh release Chroma with a document, waits for it to settle,
# then records its idle CPU (30 s of `top` on that PID only) and memory footprint, and quits that PID.
#
#   scripts/bench-app.sh <document.chroma> [idle-seconds]
#
# Prints BENCH lines (app_settle_s, app_footprint_mb, app_idle_cpu_mean_pct, app_idle_cpu_max_pct,
# app_idle_footprint_mb, app_idle_power_mw, app_idle_wakeups_hz, app_idle_p_core_energy_share). The bundle is a temporary copy with its own bundle identifier and no document
# types, so it never shares preferences, saved state or file associations with a Chroma you are using,
# and another running Chroma instance is never touched.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
# Measure under the machine-wide lock (no-op when bench.sh already holds it).
[[ "${CHROMA_BENCH_LOCKED:-}" == 1 ]] || exec "$ROOT/scripts/bench-lock.sh" "$0" "$@"
DOC="${1:?usage: scripts/bench-app.sh <document.chroma> [idle-seconds]}"
DOC="${DOC:A}"
IDLE="${2:-30}"
[[ -f "$DOC" ]] || { echo "bench-app.sh: no such file $DOC" >&2; exit 2; }

BUNDLE_ID="com.bsuite.chroma.bench"
# Resolved (/var → /private/var) so it matches the launched process's command line exactly.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-bench-app.XXXXXX")"
WORK="${WORK:A}"
APP="$WORK/Chroma Bench.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
PID=""
cleanup() {
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    kill -TERM "$PID" 2>/dev/null || true
    for _ in {1..50}; do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$PID" 2>/dev/null && kill -KILL "$PID" 2>/dev/null || true
  fi
  # Anything else still running from this run's private bundle path (never another Chroma).
  pkill -KILL -f "^$APP/Contents/MacOS/Chroma" 2>/dev/null || true
  [[ -d "$APP" ]] && "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$BUNDLE_ID.plist"  # defaults delete leaves an empty plist
  rm -rf "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Same flags as the benchmarks so the shared release build isn't rebuilt back and forth.
FLAGS=(-c release -Xswiftc -enable-testing)
swift build "${FLAGS[@]}" --product Chroma >"$WORK/build.log" 2>&1 || { tail -30 "$WORK/build.log" >&2; exit 1; }
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Chroma"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Chroma"
cp -R "${BIN:h}/Chroma_ChromaUI.bundle" "$APP/Contents/Resources/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
for key in CFBundleDocumentTypes UTExportedTypeDeclarations UTImportedTypeDeclarations; do
  plutil -remove "$key" "$APP/Contents/Info.plist" 2>/dev/null || true
done
codesign --force --sign - "$APP" >/dev/null 2>&1

footprint_mb() {
  footprint -p "$1" 2>/dev/null | awk '/Footprint:/ {
    for (i = 1; i <= NF; i++) if ($i == "Footprint:") { v = $(i+1); u = $(i+2) }
    if (u == "KB") v /= 1024; else if (u == "GB") v *= 1024; else if (u == "B") v /= 1048576
    printf "%.1f", v; exit }'
}

START=$SECONDS
# Through LaunchServices so the document arrives as a real open event; -g keeps it in the background
# (no focus stealing), -n forces a new instance. The PID is found by this run's unique bundle path.
open -g -n -a "$APP" "$DOC" --args -ApplePersistenceIgnoreState YES
for _ in {1..100}; do
  PID="$(pgrep -f "^$APP/Contents/MacOS/Chroma" | head -1)" || true
  [[ -n "$PID" ]] && break
  sleep 0.1
done
[[ -n "$PID" ]] || { echo "bench-app.sh: Chroma did not start" >&2; exit 1; }

# Settled = the footprint has been within 2% for 3 consecutive seconds (document open, first frames drawn).
prev=0; stable=0; fp=0
for _ in {1..90}; do
  sleep 1
  kill -0 "$PID" 2>/dev/null || { echo "bench-app.sh: Chroma exited early" >&2; exit 1; }
  fp="$(footprint_mb "$PID")"
  [[ -n "$fp" ]] || continue
  if (( prev > 0 && fp > 50 && fp <= prev * 1.02 && fp >= prev * 0.98 )); then (( stable += 1 )); else stable=0; fi
  prev=$fp
  (( stable >= 3 )) && break
done
echo "BENCH app_settle_s=$(( SECONDS - START ))"
echo "BENCH app_footprint_mb=$fp"

# top's first sample has no CPU delta; take IDLE more and average them.
top -l $(( IDLE + 1 )) -s 1 -pid "$PID" -stats pid,cpu 2>/dev/null \
  | awk -v pid="$PID" '$1 == pid { n++; if (n > 1) { s += $2; if ($2 > m) m = $2; c++ } }
      END { if (c) printf "BENCH app_idle_cpu_mean_pct=%.2f\nBENCH app_idle_cpu_max_pct=%.1f\n", s / c, m }'
echo "BENCH app_idle_footprint_mb=$(footprint_mb "$PID")"
# Energy while idle (kernel per-task counters; informational keys: unknown suffixes aren't gated).
"$ROOT/scripts/energy.sh" "$PID" 15 idle | awk -F'[ =]' '
  $2 == "idle_power_mw" { print "BENCH app_idle_power_mw=" $3 }
  $2 == "idle_wakeups_per_s" { print "BENCH app_idle_wakeups_hz=" $3 }
  $2 == "idle_p_core_energy_pct" { print "BENCH app_idle_p_core_energy_share=" $3 }'
