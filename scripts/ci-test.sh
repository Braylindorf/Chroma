#!/bin/zsh
# After building the tests, run scripts/ci-test.sh [part…]. Parts use separate processes so main-actor tests
# can overlap. Keep running after an ordinary failure, but stop everything if a separate GPU probe hangs.
set -uo pipefail
zmodload zsh/datetime
zmodload zsh/stat
cd "${0:A:h:h}" || exit 1
JOBS="${CHROMA_TEST_JOBS:-2}"
QUIET="${CHROMA_TEST_SILENCE:-300}"
if [[ $JOBS != <1-> || $QUIET != <1-> ]]; then
  echo "CHROMA_TEST_JOBS and CHROMA_TEST_SILENCE must be positive integers." >&2
  exit 2
fi
if [[ -z "${CHROMA_SHADERS_DIR:-}" && -f "$PWD/.build/chroma-shaders/ChromaShaders.metallib" ]]; then
  export CHROMA_SHADERS_DIR="$PWD/.build/chroma-shaders"
fi

# Start long parts early. The last filter covers every remaining suite, including non-letter names.
ORDER=(app integration-A-D integration-N-R integration-E-M integration-rest integration-S units)
typeset -A FILTER=(
  integration-A-D '[A-D]'
  integration-N-R '[N-R]'
  integration-E-M '[E-M]'
  integration-S 'S'
  integration-rest '[^A-S]'
)
typeset -aU QUEUE
QUEUE=("$@")
(( $# )) || QUEUE=($ORDER)
for name in $QUEUE; do
  if [[ $name != (app|units) && -z ${FILTER[$name]:-} ]]; then
    echo "Unknown part '$name'. Choose from: $ORDER" >&2
    exit 2
  fi
done
if (( $# && ${#QUEUE} != $# )); then
  echo "Each part may be requested only once." >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/chroma-ci-test.XXXXXX")" || exit 1
typeset -A RUNNING STARTED
FAILED=()
STUCK=()
PROBE=""
NEXT_PROBE=0
GPU_LOST=0

descendants() {
  local child
  for child in $(pgrep -P "$1"); do echo "$child"; descendants "$child"; done
}
stop() {
  local pid="$1" children
  kill -0 "$pid" 2>/dev/null || return
  children=($(descendants "$pid"))
  kill -9 $children "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
}
cleanup() {
  local pid
  [[ -z "$PROBE" ]] || stop "$PROBE"
  for pid in ${(k)RUNNING}; do stop "$pid"; done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  printf '| Part | Result | Seconds |\n| --- | --- | ---: |\n' >> "$GITHUB_STEP_SUMMARY"
fi

# One probe for the whole runner, only after a minute of silence. A missing GPU returns promptly, too.
probe() {
  if [[ -z ${CHROMA_GPU_CHECK:-} && ! -x "$WORK/gpu" ]]; then
    cat > "$WORK/gpu.swift" <<'SWIFT'
import Metal
guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue(), let work = queue.makeCommandBuffer() else { exit(1) }
work.commit()
work.waitUntilCompleted()
SWIFT
    swiftc "$WORK/gpu.swift" -o "$WORK/gpu" || exit 1
  fi
  "${CHROMA_GPU_CHECK:-$WORK/gpu}" &
  PROBE=$!
  NEXT_PROBE=$(( EPOCHSECONDS + 60 ))
}

report_stuck() {
  local log="$1" pid; shift
  echo "\n== Tests still running:"
  tr -d '\r' < "$log" | awk '
    match($0, /Test [^ (]+\(.*\) started/) { open[substr($0, RSTART + 5, RLENGTH - 13)] = 1 }
    match($0, /Test [^ (]+\(.*\) (with [0-9]+ test cases? )?(passed|failed) after/) {
      name = substr($0, RSTART + 5, RLENGTH - 5); sub(/\) (with [0-9]+ test cases? )?(passed|failed) after$/, ")", name); delete open[name] }
    END { for (name in open) print "  " name }' | sort
  for pid in "$@"; do
    [[ "$(ps -o comm= -p "$pid")" == *(swiftpm-testing-helper|xctest|actool|ibtoold|ictool) ]] || continue
    echo "== Sample of process $pid:"
    sample "$pid" 5 -file "$log.sample" >/dev/null 2>&1 || sudo -n sample "$pid" 5 -file "$log.sample" >/dev/null 2>&1
    sed '/^Binary Images:/,$d' "$log.sample"
  done
}

start() {
  local name="$1" log="$WORK/$1.log"
  local -a cmd=(swift test --skip-build --disable-xctest --ignore-lock)
  case "$name" in
    app)
      if (( JOBS > 1 )); then
        cmd=(env "CHROMA_BUNDLE_JOBS=${CHROMA_BUNDLE_JOBS:-2}" scripts/bundle.sh)
      else
        cmd=(scripts/bundle.sh)
      fi
      ;;
    units) cmd+=(--skip '^ChromaIntegrationTests\.') ;;
    *) cmd+=(--filter "^ChromaIntegrationTests\.${FILTER[$name]}") ;;
  esac
  : > "$log" || exit 1
  # A terminal keeps Swift Testing from buffering the progress the watchdog needs.
  NO_COLOR=1 TERM=dumb script -q -F "$log" "$cmd[@]" < /dev/null > /dev/null &
  RUNNING[$!]="$name"
  STARTED[$name]=$EPOCHSECONDS
  echo "$name started."
}

finish() {
  local pid="$1" name="$RUNNING[$1]" result="$2" expected=1 passed
  local log="$WORK/$name.log" elapsed=$(( EPOCHSECONDS - STARTED[$name] )) label
  unset "RUNNING[$pid]"
  # A test process that ends early can still exit successfully. Require a complete nonempty run for each target.
  if [[ $result == 0 && $name != app ]]; then
    [[ $name == units ]] && expected=4
    passed=$(grep -acE 'Test run with [1-9][0-9]* tests?( in [0-9]+ suites?)? passed after ' "$log")
    if (( passed != expected )); then
      echo "$passed of $expected test targets finished." >> "$log"
      result=1
    fi
  fi
  label="FAILED ($result)"
  [[ $result == 0 ]] && label=passed
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    printf '| %s | %s | %s |\n' "$name" "$label" "$elapsed" >> "$GITHUB_STEP_SUMMARY"
  fi
  echo "::group::$name: $label after $elapsed seconds"
  tr -d '\r' < "$log"
  echo "::endgroup::"
  case "$result" in
    0|gpu) ;;
    stuck) STUCK+=("$name") ;;
    *) FAILED+=("$name"); grep -aE '✘ Test .* recorded an issue|error: ' "$log" | head -40 ;;
  esac
}

while (( ${#QUEUE} || ${#RUNNING} )); do
  for pid in ${(k)RUNNING}; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      finish "$pid" "$?"
    fi
  done
  (( ${#QUEUE} || ${#RUNNING} )) || break
  if [[ -n "$PROBE" ]]; then
    if ! kill -0 "$PROBE" 2>/dev/null; then
      wait "$PROBE"
      PROBE=""
    elif (( EPOCHSECONDS >= NEXT_PROBE )); then
      GPU_LOST=1
    fi
  fi
  for pid in ${(k)RUNNING}; do
    name="$RUNNING[$pid]"
    log="$WORK/$name.log"
    zstat -A stamp +mtime "$log" || exit 1
    quiet=$(( EPOCHSECONDS - stamp[1] ))
    if (( GPU_LOST )); then
      stop "$pid"
      # Preserve failures already reported by a test that never got to print its summary.
      if grep -aqE '✘ Test .* (recorded an issue|failed after)|error: ' "$log"; then
        finish "$pid" 1
      else
        finish "$pid" gpu
      fi
      continue
    fi
    limit=$QUIET
    [[ $name == app ]] && limit=900
    if (( quiet >= limit )); then
      echo "\n== No output for $quiet seconds." >> "$log"
      report_stuck "$log" $(descendants "$pid") > "$log.stuck"
      cat "$log.stuck" >> "$log"
      stop "$pid"
      finish "$pid" stuck
    elif (( quiet >= 60 && EPOCHSECONDS >= NEXT_PROBE )) && [[ -z "$PROBE" ]]; then
      probe
    fi
  done
  (( GPU_LOST )) && break
  while (( ${#QUEUE} && ${#RUNNING} < JOBS )); do
    start "$QUEUE[1]"
    shift QUEUE
  done
  (( ${#RUNNING} )) && sleep 1
done

if (( GPU_LOST && ! ${#FAILED} && ! ${#STUCK} )); then
  # The retry workflow matches this exact annotation.
  echo "::error::This Mac's GPU stopped answering, so its tests could not finish."
  exit 1
fi
(( ${#STUCK} )) && echo "::error::Stuck: $STUCK"
(( ${#FAILED} )) && echo "::error::Failed: $FAILED"
(( ${#STUCK} + ${#FAILED} == 0 ))
