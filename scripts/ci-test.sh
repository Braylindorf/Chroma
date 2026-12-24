#!/bin/zsh
# Runs built tests for CI, printing each result as it comes. If nothing is printed for a while, it lists the tests still
# running, samples the test process to show where it is stuck, and stops it.
#
#   scripts/ci-test.sh <targets> <swift test arguments…>
#
# <targets> is how many test targets must report that all their tests passed. CHROMA_TEST_SILENCE (default 480) is the
# number of seconds without output that counts as stuck.
set -uo pipefail
cd "$(dirname "$0")/.."
TARGETS="$1"; shift
SILENCE="${CHROMA_TEST_SILENCE:-480}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-ci-test.XXXXXX")"
LOG="$WORK/tests.log"
trap 'rm -rf "$WORK"' EXIT
: > "$LOG"

descendants() {
  local child
  for child in $(pgrep -P "$1"); do echo "$child"; descendants "$child"; done
}

# A test process holds back its output when it writes to a pipe, so `script` gives it a terminal.
NO_COLOR=1 TERM=dumb script -q -F "$LOG" swift test --skip-build "$@" < /dev/null &
RUN=$!

while kill -0 "$RUN" 2>/dev/null; do
  sleep 2
  (( $(date +%s) - $(stat -f %m "$LOG") < SILENCE )) && continue
  echo "\n== No output for $SILENCE seconds. Tests still running:"
  tr -d '\r' < "$LOG" | awk '
    match($0, /Test [^ (]+\(.*\) started/) { open[substr($0, RSTART + 5, RLENGTH - 13)] = 1 }
    match($0, /Test [^ (]+\(.*\) (with [0-9]+ test cases? )?(passed|failed) after/) {
      name = substr($0, RSTART + 5, RLENGTH - 5); sub(/\) (with [0-9]+ test cases? )?(passed|failed) after$/, ")", name); delete open[name] }
    END { for (name in open) print "  " name }' | sort
  STUCK=($(descendants "$RUN"))
  for pid in $STUCK; do
    [[ "$(ps -o comm= -p "$pid")" == *(swiftpm-testing-helper|xctest) ]] || continue
    echo "== Sample of the test process:"
    sample "$pid" 5 -file "$WORK/sample.txt" >/dev/null 2>&1 || sudo -n sample "$pid" 5 -file "$WORK/sample.txt" >/dev/null 2>&1
    sed '/^Binary Images:/,$d' "$WORK/sample.txt"
  done
  kill -9 $STUCK "$RUN" 2>/dev/null
  wait "$RUN" 2>/dev/null
  exit 1
done
wait "$RUN"
RESULT=$?
(( RESULT == 0 )) || exit $RESULT

# A test process that ends early can still report success. Each target prints this line when it finishes.
PASSED=$(grep -cE 'Test run with [1-9][0-9]* tests? .* passed' "$LOG")
if (( PASSED != TARGETS )); then
  echo "$PASSED of $TARGETS test targets finished."
  exit 1
fi
