#!/bin/zsh
# Chroma performance gate. Runs every benchmark size × pixel format in its own process, writes
# Benchmarks/results/<date>-<sha>.{json,md}, and compares against Benchmarks/baseline.json with the
# budgets in Benchmarks/budgets.json. Exits non-zero on a regression or an untracked budget breach.
#
#   scripts/bench.sh                       full gate (simple, medium, complex × rgba8, rgba16u)
#   scripts/bench.sh --sizes complex --formats rgba8
#   scripts/bench.sh --update-baseline     accept this run as the new baseline (for the configs run)
#
# Options:
#   --sizes a,b        sizes to run (simple,medium,complex)
#   --formats a,b      pixel formats (rgba8,rgba16u,rgba16f)
#   --runs N           processes per config; metrics are the median across runs (default 1)
#   --repeats N        in-process samples per single-shot timing block (default 3)
#   --no-confirm       don't re-run failing configs (by default a failing config is re-run until it
#                      has 3 runs, and the gate re-judges the medians: one noisy run can't fail it)
#   --update-baseline  write this run into Benchmarks/baseline.json
#   --app              also run scripts/bench-app.sh (idle CPU and footprint of the real app)
#   --skip-build       reuse the existing release build
#
# Everything temporary lives in one directory that is removed on exit (also on Ctrl-C); child
# processes get it as TMPDIR, so files they create can't outlive the run.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
ORIG_ARGS=("$@")

SIZES=(simple medium complex)
FORMATS=(rgba8 rgba16u)
RUNS=1
REPEATS=3
CONFIRM=1
UPDATE=0
APP=0
BUILD=1
while (( $# )); do
  case "$1" in
    --sizes) SIZES=(${(s:,:)2}); shift 2 ;;
    --formats) FORMATS=(${(s:,:)2}); shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --repeats) REPEATS="$2"; shift 2 ;;
    --no-confirm) CONFIRM=0; shift ;;
    --update-baseline) UPDATE=1; shift ;;
    --app) APP=1; shift ;;
    --skip-build) BUILD=0; shift ;;
    -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "bench.sh: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
for s in $SIZES; do [[ "$s" == (simple|medium|complex) ]] || { echo "bench.sh: unknown size $s" >&2; exit 2; }; done
for f in $FORMATS; do [[ "$f" == (rgba8|rgba16u|rgba16f) ]] || { echo "bench.sh: unknown format $f" >&2; exit 2; }; done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-bench.XXXXXX")"
CHILD_PID=""
# Stops a process and everything it started (SwiftPM runs tests in helper processes). Only ever
# called with our own child's PID, so other Chroma instances are never touched.
kill_tree() {
  local pid=$1 kid
  for kid in $(pgrep -P "$pid" 2>/dev/null); do kill_tree "$kid"; done
  kill -TERM "$pid" 2>/dev/null || true
}
cleanup() {
  if [[ -n "$CHILD_PID" ]] && kill -0 "$CHILD_PID" 2>/dev/null; then
    kill_tree "$CHILD_PID"
    wait "$CHILD_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'echo "\nbench.sh: interrupted" >&2; exit 130' INT TERM
mkdir -p "$WORK/logs" "$WORK/tmp" "$WORK/fixtures"

# Runs a command in the background and waits for it, so a Ctrl-C can stop exactly that process.
run() {
  "$@" &
  CHILD_PID=$!
  local rc=0
  wait "$CHILD_PID" || rc=$?
  CHILD_PID=""
  return $rc
}

SHA="$(git rev-parse --short=10 HEAD)"
[[ -n "$(git status --porcelain)" ]] && SHA="$SHA-dirty"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
SWIFT_FLAGS=(-c release -Xswiftc -enable-testing)

echo "==> Building release tests"
run swiftc -O -o "$WORK/bench-report" scripts/bench-report.swift
if (( BUILD )); then
  run swift build "${SWIFT_FLAGS[@]}" --build-tests >"$WORK/build.log" 2>&1 || { tail -40 "$WORK/build.log"; exit 1; }
fi
# Measure under the machine-wide lock (scripts/bench-lock.sh) so parallel worktrees never benchmark at
# the same time. The build above runs unlocked; the locked re-run skips it.
if [[ "${CHROMA_BENCH_LOCKED:-}" != 1 ]]; then
  rm -rf "$WORK"
  trap - EXIT
  exec "$ROOT/scripts/bench-lock.sh" "$0" "${ORIG_ARGS[@]}" --skip-build
fi

LOAD_START="$(sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}')"
POWER="$(pmset -g ps 2>/dev/null | head -1 | sed -E "s/.*'(.*)'.*/\1/")"
NCPU="$(sysctl -n hw.ncpu)"
if (( ${LOAD_START%.*} >= NCPU / 2 )); then
  echo "warning: load average $LOAD_START on $NCPU cores — other work will inflate timings" >&2
fi
# Other test runs (e.g. benchmarks in another worktree) compete for the GPU and memory bandwidth.
OTHERS="$({ pgrep -f 'swiftpm-testing-helper|xctest' 2>/dev/null || true; } | wc -l | tr -d ' ')"
(( OTHERS > 0 )) && echo "warning: $OTHERS other test process(es) running — timings will be noisy" >&2

# bench_config <size> <format> <run#>: one ResourceBenchmarks process, then fresh-process opens of the
# .chroma and .psd it saved. All BENCH lines land in logs/<size>-<format>-<run>.log.
bench_config() {
  local size=$1 fmt=$2 n=$3
  local log="$WORK/logs/$size-$fmt-$n.log" fx="$WORK/fixtures/$size-$fmt"
  local started=$SECONDS
  printf "==> %-8s %-8s run %d … " "$size" "$fmt" "$n"
  rm -rf "$fx"
  local -x CHROMA_BENCH_FORMAT=$fmt CHROMA_BENCH_REPEATS=$REPEATS TMPDIR="$WORK/tmp"
  if ! CHROMA_BENCH=$size CHROMA_BENCH_OUT="$fx" run swift test "${SWIFT_FLAGS[@]}" --skip-build \
        --filter ResourceBenchmarks >"$log" 2>&1; then
    echo "FAILED"; grep -E "error|Issue|failed|Fatal" "$log" | head -20 >&2; return 1
  fi
  for label in chroma psd; do
    if ! CHROMA_BENCH_OPEN="$fx/p.$label" CHROMA_BENCH_OPEN_LABEL=$label run swift test "${SWIFT_FLAGS[@]}" \
          --skip-build --filter BenchFreshOpen >>"$log" 2>&1; then
      echo "FAILED (fresh open $label)"; tail -20 "$log" >&2; return 1
    fi
  done
  if (( APP )) && [[ "$size" == complex ]]; then
    cp "$fx/p.chroma" "$WORK/app-$fmt.chroma"
  fi
  rm -rf "$fx" "$WORK/tmp"/*(N)
  echo "$(( SECONDS - started )) s"
}

for size in $SIZES; do
  for fmt in $FORMATS; do
    for (( n = 1; n <= RUNS; n++ )); do bench_config $size $fmt $n; done
  done
done

if (( APP )); then
  for fmt in $FORMATS; do
    doc="$WORK/app-$fmt.chroma"
    [[ -f "$doc" ]] || continue
    printf "==> app      %-8s idle … " "$fmt"
    TMPDIR="$WORK/tmp" run scripts/bench-app.sh "$doc" >"$WORK/logs/app-$fmt-1.log" 2>&1 \
      || { echo "FAILED"; tail -20 "$WORK/logs/app-$fmt-1.log" >&2; exit 1; }
    echo "done"
  done
fi

LOAD_END="$(sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}')"
mkdir -p Benchmarks/results
STAMP="$(date +%Y-%m-%d)-$SHA"
OUT="Benchmarks/results/$STAMP"
for (( k = 2; ; k++ )); do [[ -e "$OUT.json" ]] || break; OUT="Benchmarks/results/$STAMP-$k"; done

collect() {
  "$WORK/bench-report" collect "$WORK/logs" "$OUT.json" --sha "$SHA" --branch "$BRANCH" --repeats "$REPEATS" \
    --note "load_avg_start=$LOAD_START" --note "load_avg_end=$LOAD_END" --note "power=$POWER" --note "other_test_processes_at_start=$OTHERS"
}
compare() {
  "$WORK/bench-report" compare "$OUT.json" --baseline Benchmarks/baseline.json --budgets Benchmarks/budgets.json \
    --markdown "$OUT.md" --failing "$WORK/failing.txt" >"$WORK/report.md"
}

collect
STATUS=0
compare || STATUS=$?
(( STATUS > 1 )) && { cat "$WORK/report.md"; exit $STATUS; }

if (( STATUS == 1 && CONFIRM && ! UPDATE )); then
  echo "==> Confirming failing configs with more runs: $(tr '\n' ' ' < "$WORK/failing.txt")"
  for config in $(cat "$WORK/failing.txt"); do
    size=${config%/*}; fmt=${config#*/}
    [[ "$size" == (simple|medium|complex) ]] || continue  # app smoke numbers aren't re-run
    for (( n = RUNS + 1; n <= 3; n++ )); do bench_config $size $fmt $n; done
  done
  collect
  STATUS=0
  compare || STATUS=$?
fi

cat "$WORK/report.md"
echo
echo "Results: $OUT.json"
echo "Report:  $OUT.md"

if (( UPDATE )); then
  "$WORK/bench-report" baseline "$OUT.json" Benchmarks/baseline.json
  # Re-judge against the new baseline: only budget breaches (and missing metrics) can fail now.
  STATUS=0
  "$WORK/bench-report" compare "$OUT.json" --baseline Benchmarks/baseline.json --budgets Benchmarks/budgets.json \
    --failing "$WORK/failing.txt" >/dev/null || STATUS=$?
fi
exit $STATUS
