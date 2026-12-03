#!/bin/zsh
# Compare release benchmarks from a base revision and the current working tree.
#
#   scripts/bench-ab.sh <base-revision> [options]
#
#   --sizes a,b         simple,medium,complex (default complex)
#   --formats a,b       rgba8,rgba16u,rgba16f (default rgba8)
#   --pairs N           pairs per comparison, at least 3 (default 3)
#   --repeats N         in-process samples per timing block (default 3)
#   --scenario resource Run ResourceBenchmarks only, skipping both fresh opens
#   --mirror PATH       local PrismColor Git repository with the pinned version
#
# Reports go in Benchmarks/results/ab-*.{md,json}. Exit 1 means a regression or budget
# breach, 2 means the comparison could not complete, and 130 means interrupted.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"

usage() { sed -n '2,14p' "$ROOT/scripts/bench-ab.sh" | sed 's/^# \{0,1\}//'; }
fail() { echo "bench-ab: $*" >&2; exit 2; }
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  ''|-*) usage >&2; exit 2 ;;
esac
BASE="$(git rev-parse --verify --end-of-options "$1^{commit}")" || fail "unknown base revision $1"
shift

SIZES=(complex)
FORMATS=(rgba8)
PAIRS=3
REPEATS=3
SCENARIO=all
MIRROR=""
while (( $# )); do
  if [[ "$1" == (-h|--help) ]]; then usage; exit 0; fi
  (( $# >= 2 )) && [[ -n "$2" ]] || fail "$1 requires a value"
  case "$1" in
    --sizes) SIZES=("${(@s:,:)2}") ;;
    --formats) FORMATS=("${(@s:,:)2}") ;;
    --pairs) PAIRS="$2" ;;
    --repeats) REPEATS="$2" ;;
    --scenario) SCENARIO="$2" ;;
    --mirror) MIRROR="${2:A}" ;;
    *) fail "unknown option $1 (see --help)" ;;
  esac
  shift 2
done
for s in "${SIZES[@]}"; do [[ "$s" == (simple|medium|complex) ]] || fail "unknown size '$s'"; done
for f in "${FORMATS[@]}"; do [[ "$f" == (rgba8|rgba16u|rgba16f) ]] || fail "unknown format '$f'"; done
SIZES=("${(@u)SIZES}")
FORMATS=("${(@u)FORMATS}")
[[ "$PAIRS" =~ '^[1-9][0-9]{0,3}$' ]] && (( PAIRS >= 3 )) || fail "--pairs needs an integer from 3 to 9999"
[[ "$REPEATS" =~ '^[1-9][0-9]{0,3}$' ]] || fail "--repeats needs an integer from 1 to 9999"
[[ "$SCENARIO" == (all|resource) ]] || fail "unknown scenario '$SCENARIO'"
[[ -z "$MIRROR" || -d "$MIRROR" ]] || fail "no mirror directory at $MIRROR"

WORK="$(mktemp -d "$ROOT/.build-bench-ab.XXXXXX")"
CHILD_PID=""
# Stop only children of this invocation, including the SwiftPM test helper and lock holder.
kill_tree() {
  local pid=$1 kid
  for kid in $(pgrep -P "$pid" 2>/dev/null); do kill_tree "$kid"; done
  kill -TERM "$pid" 2>/dev/null || true
}
cleanup() {
  if [[ -n "$CHILD_PID" ]]; then
    kill_tree "$CHILD_PID"
    wait "$CHILD_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'echo "bench-ab: interrupted" >&2; exit 130' INT TERM

run() {
  "$@" &
  CHILD_PID=$!
  local rc=0
  wait "$CHILD_PID" || rc=$?
  CHILD_PID=""
  return $rc
}

mkdir -p "$WORK"/{base,candidate,measurements,tmp}
export TMPDIR="$WORK/tmp"
export CLANG_MODULE_CACHE_PATH="$WORK/clang-cache"
# This script always goes through the lock itself, even with a nested marker in the environment.
unset CHROMA_BENCH_LOCKED CHROMA_BENCH CHROMA_BENCH_OPEN CHROMA_BENCH_OPEN_LABEL CHROMA_BENCH_OUT CHROMA_BENCH_KEEP
SHA="$(git rev-parse HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
DIRTY=false
[[ -z "$(git --no-optional-locks status --porcelain)" ]] || DIRTY=true

# A committed source snapshot avoids touching shared worktree metadata. The candidate snapshot
# contains the live tracked files and non-ignored additions, including unstaged edits and deletions.
echo "==> Snapshotting base ${BASE[1,10]} and candidate ${SHA[1,10]}"
git archive "$BASE" | tar -xf - -C "$WORK/base" || fail "could not snapshot the base"
git ls-files --deduplicate -z --cached --others --exclude-standard >"$WORK/candidate-files"
while IFS= read -r -d '' path_name; do
  [[ -d "$path_name" && ! -L "$path_name" ]] && continue
  [[ -e "$path_name" || -L "$path_name" ]] && printf '%s\0' "$path_name"
done <"$WORK/candidate-files" >"$WORK/present-files" || true
tar -cf - --null -T "$WORK/present-files" | tar -xf - -C "$WORK/candidate" || fail "could not snapshot the candidate"
cp Benchmarks/budgets.json "$WORK/budgets.json"

SWIFT_FLAGS=(-c release -Xswiftc -enable-testing)
SWIFT_PACKAGE_FLAGS=(--manifest-cache local --disable-dependency-cache
  --cache-path "$WORK/swiftpm-cache" --security-path "$WORK/swiftpm-security" --force-resolved-versions)
swift_package() {
  local side=$1 action=$2
  shift 2
  swift "$action" --package-path "$WORK/$side" --scratch-path "$WORK/build-$side" \
    "${SWIFT_PACKAGE_FLAGS[@]}" "$@"
}

build() {
  local side=$1 log="$WORK/build-$1.log" config="$WORK/$1/.swiftpm/configuration"
  mkdir -p "$config"
  if [[ -f "$ROOT/.swiftpm/configuration/mirrors.json" ]]; then
    cp "$ROOT/.swiftpm/configuration/mirrors.json" "$config/"
  fi
  if [[ -n "$MIRROR" ]]; then
    swift_package "$side" package config set-mirror --original https://github.com/Braylindorf/PrismColor \
      --mirror "file://$MIRROR" || fail "could not configure the PrismColor mirror for $side"
  fi
  echo "==> Building $side release tests"
  if ! run swift_package "$side" build "${SWIFT_FLAGS[@]}" --build-tests >"$log" 2>&1; then
    tail -40 "$log" >&2
    fail "$side build failed (use --mirror PATH for an offline PrismColor checkout)"
  fi
}

build base
build candidate
cp scripts/bench-report.swift "$WORK/main.swift"
run swiftc -module-cache-path "$WORK/clang-cache" -O -D CHROMA_BENCH_AB -o "$WORK/bench-report" \
  "$WORK/main.swift" scripts/bench-ab-report.swift || fail "could not compile the report tool"

# The child samples one-minute load after acquiring the lock and just before releasing it.
# A fixture belongs to one arm of one pair; its fresh opens always read that arm's own files.
measure() {
  local size=$1 fmt=$2 pair=$3 arm=$4 phase=$5 side=$6
  local dir="$WORK/measurements/$size/$fmt/$pair/$arm"
  mkdir -p "$dir"
  local -x CHROMA_BENCH_FORMAT=$fmt CHROMA_BENCH_REPEATS=$REPEATS
  local suite=BenchFreshOpen
  local -x CHROMA_BENCH='' CHROMA_BENCH_OUT='' CHROMA_BENCH_OPEN='' CHROMA_BENCH_OPEN_LABEL=''
  # An unset CHROMA_BENCH matters: Swift Testing enables the resource test on presence.
  if [[ "$phase" == resource ]]; then
    suite=ResourceBenchmarks
    CHROMA_BENCH=$size
    [[ "$SCENARIO" == all ]] && CHROMA_BENCH_OUT="$dir/fixture"
  else
    CHROMA_BENCH_OPEN="$dir/fixture/p.$phase"
    CHROMA_BENCH_OPEN_LABEL=$phase
  fi
  if ! run "$ROOT/scripts/bench-lock.sh" /bin/zsh -c '
    load() { LC_ALL=C uptime | awk -F "load averages?: " "NF > 1 {split(\$2, a, /[ ,]+/); print a[1]}"; }
    before=$(load)
    if [[ -z "$CHROMA_BENCH" ]]; then unset CHROMA_BENCH CHROMA_BENCH_OUT; fi
    if [[ -z "$CHROMA_BENCH_OPEN" ]]; then unset CHROMA_BENCH_OPEN CHROMA_BENCH_OPEN_LABEL; fi
    if [[ -z "${CHROMA_BENCH_OUT:-}" ]]; then unset CHROMA_BENCH_OUT; fi
    log=$1
    shift
    started=$SECONDS
    "$@" >"$log" 2>&1
    rc=$?
    printf "%s\t%s\t%s\n" "${before:-unknown}" "$(load)" "$(( SECONDS - started ))" >"$log.load"
    exit $rc
  ' bench-ab "$dir/$phase.log" swift test --package-path "$WORK/$side" --scratch-path "$WORK/build-$side" \
    "${SWIFT_PACKAGE_FLAGS[@]}" "${SWIFT_FLAGS[@]}" --skip-build --filter "$suite"; then
    tail -30 "$dir/$phase.log" >&2
    fail "$size/$fmt pair $pair $arm $phase failed"
  fi
  [[ "$phase" != psd ]] || rm -rf "$dir/fixture"
}

PHASES=(resource)
[[ "$SCENARIO" == all ]] && PHASES+=(chroma psd)
for size in $SIZES; do
  for fmt in $FORMATS; do
    for (( pair = 1; pair <= PAIRS; pair++ )); do
      echo "==> $size/$fmt pair $pair/$PAIRS (A/B and A/A)"
      for phase in $PHASES; do
        if (( pair % 2 )); then
          measure "$size" "$fmt" "$pair" a "$phase" base
          measure "$size" "$fmt" "$pair" b "$phase" candidate
          measure "$size" "$fmt" "$pair" aa-a "$phase" base
          measure "$size" "$fmt" "$pair" aa-b "$phase" base
        else
          measure "$size" "$fmt" "$pair" aa-b "$phase" base
          measure "$size" "$fmt" "$pair" aa-a "$phase" base
          measure "$size" "$fmt" "$pair" b "$phase" candidate
          measure "$size" "$fmt" "$pair" a "$phase" base
        fi
      done
    done
  done
done

mkdir -p Benchmarks/results
# The scratch suffix keeps result paths distinct for concurrent invocations.
OUT="Benchmarks/results/ab-$(date +%Y-%m-%d)-${BASE[1,10]}-${SHA[1,10]}-${WORK##*.}"
RESULT=0
"$WORK/bench-report" paired "$WORK/measurements" "$WORK/budgets.json" "$OUT" \
  "$BASE" "$SHA" "$BRANCH" "$DIRTY" "$PAIRS" "$REPEATS" "$SCENARIO" "$SECONDS" || RESULT=$?
(( RESULT <= 1 )) || fail "could not write the comparison"
echo "Report:  $OUT.md"
echo "Results: $OUT.json"
exit $RESULT
