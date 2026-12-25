#!/bin/zsh
# Exercise the real queue, terminal and watchdog without building the app or running Swift.
set -eu
cd "${0:A:h:h}"
unset CHROMA_TEST_JOBS CHROMA_TEST_SILENCE GITHUB_STEP_SUMMARY
work=$(mktemp -d "${TMPDIR:-/tmp}/chroma-ci-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/scripts" "$work/bin"
cp scripts/ci-test.sh "$work/scripts/"
cd "$work"
export PATH="$work/bin:$PATH"
cat > bin/swift <<'STUB'
#!/bin/zsh
[[ "$1" == test && "$2" == --skip-build ]] || exit 2
echo "$@" >> calls
count=1
[[ " $* " == *' --skip '* ]] && count=4
case "$MODE" in
  early) count=3 ;;
  empty) count=0 ;;
  free) echo '✔ Test run with 1 test passed after 0.1 seconds.'; exit 0 ;;
  stuck) echo '◇ Test waiting() started.'; exec sleep 10 ;;
esac
for ((i=0; i<count; i++)); do
  echo '✔ Test run with 10 tests in 1 suite passed after 0.1 seconds.'
done
[[ $MODE != failed ]]
STUB
cat > scripts/bundle.sh <<'STUB'
#!/bin/zsh
echo app >> calls
STUB
chmod +x bin/swift scripts/bundle.sh

check() {
  local expected=$1 code=0
  export MODE="$2"
  shift 2
  : > calls
  scripts/ci-test.sh "$@" > log 2>&1 || code=$?
  if (( code != expected )); then
    cat log
    echo "Expected $expected for $MODE $*, got $code." >&2
    exit 1
  fi
}

check 2 invalid unknown
check 2 duplicate integration-S integration-S
CHROMA_TEST_JOBS=0 check 2 invalid units
check 0 success
[[ $(sort -u calls | wc -l) -eq 7 ]]
check 0 free integration-S
check 1 early units
grep -q '3 of 4 test targets finished' log
check 1 empty integration-S
CHROMA_TEST_JOBS=1 check 1 failed integration-S app
# A process that printed a passing summary still failed. The next part must run anyway.
grep -q '^app$' calls
CHROMA_TEST_SILENCE=1 check 1 stuck integration-S
grep -q '^  waiting()' log
grep -q '^::error::Stuck: integration-S' log
echo "CI runner checks passed."
