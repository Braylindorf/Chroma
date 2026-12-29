#!/bin/zsh
# Exercise the real queue, terminal and watchdog without building the app or running Swift.
set -eu
cd "${0:A:h:h}"
package="$PWD/Package.swift"
unset CHROMA_TEST_JOBS CHROMA_TEST_SILENCE GITHUB_STEP_SUMMARY
work=$(mktemp -d "${TMPDIR:-/tmp}/chroma-ci-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
# A test in the shared helpers would run again in every target that links them.
if grep -rnE '@(Test|Suite)' Tests/ChromaTestSupport; then
  echo "Move these tests out of ChromaTestSupport." >&2
  exit 1
fi
mkdir -p "$work/scripts" "$work/bin"
cp scripts/ci-test.sh scripts/ci-cache-mtimes.py scripts/compile-shaders.sh "$work/scripts/"
cd "$work"
export PATH="$work/bin:$PATH"
cat > bin/swift <<'STUB'
#!/bin/zsh
[[ "$1" == test && "$2" == --skip-build ]] || exit 2
echo "$@" >> calls
count=1
case "$MODE" in
  early) count=0 ;;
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
check 2 duplicate interface-A-D interface-A-D
CHROMA_TEST_JOBS=0 check 2 invalid unit-core
check 0 success
[[ $(sort -u calls | wc -l) -eq $(sed -n '/^ORDER=(/,/^)/p' scripts/ci-test.sh | grep -c '^  ') ]]
# Keep timing-sensitive suites from competing for the same process's workers and main actor.
for filter in 'ChromaDocumentTests\.' 'ChromaRenderTests\.' 'ChromaInterfaceTests\.[E-N]'; do
  grep -F "$filter" calls | grep -q -- '--no-parallel'
done
[[ $(grep -c -- '--no-parallel' calls) -eq 3 ]]
check 0 free interface-A-D
check 1 early unit-core
grep -q '0 of 1 test targets finished' log
check 1 empty interface-A-D
CHROMA_TEST_JOBS=1 check 1 failed interface-A-D app
# A process that printed a passing summary still failed. The next part must run anyway.
grep -q '^app$' calls
CHROMA_TEST_SILENCE=1 check 1 stuck interface-A-D
grep -q '^  waiting()' log
grep -q '^::error::Stuck: interface-A-D' log

# Verify mtime save/restore preserves unchanged timestamps and keeps edited or new files fresh.
mkdir -p Sources/Demo
printf 'alpha\n' > Sources/Demo/Unchanged.swift
printf 'beta\n' > Sources/Demo/Changed.swift
touch -t 202501010101 Sources/Demo/Unchanged.swift Sources/Demo/Changed.swift
python3 scripts/ci-cache-mtimes.py restore .build/mtimes.tsv | grep -q 'building cold'
python3 scripts/ci-cache-mtimes.py save .build/mtimes.tsv | grep -q 'Saved mtimes for 2 files'
touch Sources/Demo/Unchanged.swift
printf 'beta-edited\n' > Sources/Demo/Changed.swift
printf 'gamma\n' > Sources/Demo/Added.swift
python3 scripts/ci-cache-mtimes.py restore .build/mtimes.tsv | grep -q 'Restored mtimes for 1 unchanged files (2 changed or new)'
python3 - <<'PY'
import os
unchanged = os.stat("Sources/Demo/Unchanged.swift").st_mtime
changed = os.stat("Sources/Demo/Changed.swift").st_mtime
added = os.stat("Sources/Demo/Added.swift").st_mtime
assert unchanged < changed - 1000, (unchanged, changed)
assert unchanged < added - 1000, (unchanged, added)
PY

# Verify compile-shaders.sh compiles once, skips on cache hit, and recompiles on shader source change.
mkdir -p Sources/ChromaRender/Shaders Sources/ChromaRender/Canvas Sources/ChromaRender/Compositor
cat > Sources/ChromaRender/Shaders/ShaderSources.swift <<'SWIFT'
enum ShaderSources { static var complete: String { preview } }
SWIFT
cat > Sources/ChromaRender/Canvas/CanvasRegionShader.swift <<'SWIFT'
enum CanvasRegionShader {}
SWIFT
cat > Sources/ChromaRender/Compositor/Compositor+Preview.swift <<'SWIFT'
struct Ignored {}
extension ShaderSources {
    static let preview = "kernel void demo() {}"
}
SWIFT
cat > bin/xcrun <<'STUB'
#!/bin/zsh
case "$1" in
  metal)
    [[ "${2:-}" == --version ]] && exit 0
    echo metal >> "$PWD/shader-calls"
    while (( $# )); do [[ "$1" == -o ]] && { shift; printf 'air' > "$1"; exit 0; }; shift; done
    ;;
  metallib)
    [[ "${2:-}" == --version ]] && exit 0
    echo metallib >> "$PWD/shader-calls"
    while (( $# )); do [[ "$1" == -o ]] && { shift; printf 'metallib' > "$1"; exit 0; }; shift; done
    ;;
  *) exec /usr/bin/xcrun "$@" ;;
esac
STUB
cat > bin/swiftc <<'STUB'
#!/bin/zsh
echo swiftc >> "$PWD/swiftc-calls"
exec /usr/bin/swiftc "$@"
STUB
chmod +x bin/xcrun bin/swiftc
scripts/compile-shaders.sh "$work/shaders" | grep -q 'Compiled shaders'
[[ $(wc -l < "$work/shader-calls") -eq 2 ]]
[[ $(wc -l < "$work/swiftc-calls") -eq 1 ]]
[[ -f "$work/shaders/ChromaShaders.metallib" && -f "$work/shaders/ChromaShaders.sha256" && -f "$work/shaders/ChromaShaders.inputs.sha256" ]]
# Fast path skips both swiftc and xcrun metal when shader inputs are unchanged.
scripts/compile-shaders.sh "$work/shaders" | grep -q 'Precompiled shaders up to date'
[[ $(wc -l < "$work/shader-calls") -eq 2 ]]
[[ $(wc -l < "$work/swiftc-calls") -eq 1 ]]
# Editing Swift code outside `extension ShaderSources` still hits the fast path.
printf 'struct Ignored { let x = 1 }\nextension ShaderSources {\n    static let preview = "kernel void demo() {}"\n}\n' > Sources/ChromaRender/Compositor/Compositor+Preview.swift
scripts/compile-shaders.sh "$work/shaders" | grep -q 'Precompiled shaders up to date'
[[ $(wc -l < "$work/shader-calls") -eq 2 ]]
[[ $(wc -l < "$work/swiftc-calls") -eq 1 ]]
# Editing shader source recompiles both generator and Metal library.
printf 'struct Ignored { let x = 1 }\nextension ShaderSources {\n    static let preview = "kernel void demo2() {}"\n}\n' > Sources/ChromaRender/Compositor/Compositor+Preview.swift
scripts/compile-shaders.sh "$work/shaders" | grep -q 'Compiled shaders'
[[ $(wc -l < "$work/shader-calls") -eq 4 ]]
[[ $(wc -l < "$work/swiftc-calls") -eq 2 ]]
# Every test target has a part, every part is in the queue, and each target's parts cover every possible suite name once.
python3 - "$package" <<'PY'
import re, string, sys

script = open("scripts/ci-test.sh").read()
def block(name):
    found = re.search(rf"^(?:typeset -A )?{name}=\(\n(.*?)\n\)", script, re.S | re.M)
    assert found, f"{name} missing"
    return [line.split(None, 1) for line in found[1].splitlines()]

order = [line[0] for line in block("ORDER")]
target = dict(block("TARGET"))
letters = {name: pattern.strip("'") for name, pattern in block("FILTER")}
built = set(re.findall(r'\.testTarget\(\s*name: "(\w+)"', open(sys.argv[1]).read()))
assert set(target.values()) == built, f"Test targets without a part, or the reverse: {set(target.values()) ^ built}"
assert sorted(order) == sorted(["app", *target]), f"Parts missing from ORDER, or the reverse: {set(order) ^ {'app', *target}}"
assert letters.keys() <= target.keys(), f"Filters without a part: {letters.keys() - target.keys()}"

chars = string.ascii_letters + string.digits + "_"
for name in built:
    parts = {part: re.compile(letters.get(part, "")) for part in target if target[part] == name}
    for sample in (first + second for first in chars for second in ("", *chars)):
        matches = [part for part, pattern in parts.items() if pattern.match(sample)]
        assert len(matches) == 1, f"Suite prefix {sample!r} of {name} matched {matches}"
PY
echo "CI runner checks passed."
