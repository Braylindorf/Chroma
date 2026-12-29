#!/bin/zsh
# After building the tests, run scripts/ci-test.sh [part…]. Parts use separate processes so main-actor tests
# can overlap. Keep running after an ordinary failure, but stop everything if a separate GPU probe hangs.
set -uo pipefail
zmodload zsh/datetime
zmodload zsh/stat
cd "${0:A:h:h}" || exit 1
JOBS="${CHROMA_TEST_JOBS:-3}"
QUIET="${CHROMA_TEST_SILENCE:-300}"
if [[ $JOBS != <1-> || $QUIET != <1-> ]]; then
  echo "CHROMA_TEST_JOBS and CHROMA_TEST_SILENCE must be positive integers." >&2
  exit 2
fi
if [[ -z "${CHROMA_SHADERS_DIR:-}" && -f "$PWD/.build/chroma-shaders/ChromaShaders.metallib" ]]; then
  export CHROMA_SHADERS_DIR="$PWD/.build/chroma-shaders"
fi

# Start long parts early. Each part runs one test target, or the suites in it whose names begin with its letters.
# The parts of a target cover every possible suite name once.
ORDER=(
  app
  interface-A-D
  geometry-rest
  unit-render
  document
  interface-rest
  painting-A-G
  geometry-A-P
  painting-rest
  interface-O-R
  interface-E-N
  unit-tools
  unit-io
  integration
  unit-core
)
typeset -A TARGET=(
  interface-A-D ChromaInterfaceTests
  interface-E-N ChromaInterfaceTests
  interface-O-R ChromaInterfaceTests
  interface-rest ChromaInterfaceTests
  geometry-A-P ChromaGeometryTests
  geometry-rest ChromaGeometryTests
  painting-A-G ChromaPaintingTests
  painting-rest ChromaPaintingTests
  document ChromaDocumentTests
  integration ChromaIntegrationTests
  unit-core ChromaCoreTests
  unit-render ChromaRenderTests
  unit-tools ChromaToolsTests
  unit-io ChromaIOTests
)
typeset -A FILTER=(
  interface-A-D '[A-D]'
  interface-E-N '[E-N]'
  interface-O-R '[O-R]'
  interface-rest '[^A-R]'
  geometry-A-P '[A-P]'
  geometry-rest '[^A-P]'
  painting-A-G '[A-G]'
  painting-rest '[^A-G]'
)

# Launch built test bundles directly through swiftpm-testing-helper when available to skip
# SwiftPM manifest/plan overhead per shard. Falls back to `swift test --skip-build` otherwise.
HELPER=""
BIN_DIR="${CHROMA_TEST_BIN_DIR:-}"
HELPER_DYLD_FRAMEWORKS=""
HELPER_DYLD_LIBS=""
if [[ "${CHROMA_DIRECT_TEST_HELPER:-1}" == 1 ]] && command -v xcrun >/dev/null 2>&1 && command -v xcode-select >/dev/null 2>&1; then
  SWIFT_BIN="$(xcrun --find swift 2>/dev/null || true)"
  DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$SWIFT_BIN" && -n "$DEV_DIR" && -x "${SWIFT_BIN:h:h}/libexec/swift/pm/swiftpm-testing-helper" ]]; then
    if [[ -z "$BIN_DIR" ]]; then
      BIN_DIR="$(swift build --show-bin-path 2>/dev/null || true)"
    fi
    if [[ -n "$BIN_DIR" && -x "$BIN_DIR/ChromaIntegrationTests.xctest/Contents/MacOS/ChromaIntegrationTests" ]]; then
      HELPER="${SWIFT_BIN:h:h}/libexec/swift/pm/swiftpm-testing-helper"
      HELPER_DYLD_FRAMEWORKS="$DEV_DIR/Platforms/MacOSX.platform/Developer/Library/Frameworks"
      HELPER_DYLD_LIBS="$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib:${SWIFT_BIN:h:h}/lib/swift/macosx"
    fi
  fi
fi
typeset -aU QUEUE
QUEUE=("$@")
(( $# )) || QUEUE=($ORDER)
for name in $QUEUE; do
  if [[ $name != app && -z ${TARGET[$name]:-} ]]; then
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
    *)
      local target="${TARGET[$name]}" filter="${FILTER[$name]:-}"
      local bundle="$BIN_DIR/${target}.xctest/Contents/MacOS/${target}"
      if [[ -n "$HELPER" && -x "$bundle" ]]; then
        cmd=(env "DYLD_FRAMEWORK_PATH=$HELPER_DYLD_FRAMEWORKS" "DYLD_LIBRARY_PATH=$HELPER_DYLD_LIBS" "$HELPER" --test-bundle-path "$bundle" "$bundle" --testing-library swift-testing)
        [[ -z "$filter" ]] || cmd+=(--filter "^${target}\.${filter}")
      else
        cmd+=(--filter "^${target}\.${filter}")
      fi
      # Document tests can each block a Swift worker on a simulated disk wait. The paint and
      # field-editing tests need their main actor to deliver frames and preview updates.
      # Keep concurrency inside each test and across processes, but isolate these cases.
      case "$name" in
        document|unit-render|interface-E-N) cmd+=(--no-parallel) ;;
      esac
      ;;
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
  # While the Release app compiles (using CHROMA_BUNDLE_JOBS cores), run at most one test shard alongside it so
  # compilation does not starve tests. Once `app` finishes, use all `JOBS` slots.
  slot_limit=$JOBS
  if (( JOBS > 1 )) && { [[ "${RUNNING[(r)app]:-}" == app ]] || { (( ${#QUEUE} )) && [[ "${QUEUE[1]}" == app ]]; }; }; then
    slot_limit=2
  fi
  while (( ${#QUEUE} && ${#RUNNING} < slot_limit )); do
    start "$QUEUE[1]"
    shift QUEUE
    if (( JOBS > 1 )) && [[ "${RUNNING[(r)app]:-}" == app ]]; then
      slot_limit=2
    fi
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
