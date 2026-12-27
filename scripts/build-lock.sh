#!/bin/zsh
# Runs a build while holding Chroma's machine-wide build lock, so parallel worktrees compile the tests
# that drive EditorSession one at a time. A single one of those builds can use several gigabytes of memory.
#
#   scripts/build-lock.sh swift build --product ChromaInterfaceTests
#
# Use it for --build-tests and for ChromaInterfaceTests, ChromaGeometryTests, ChromaPaintingTests,
# ChromaDocumentTests and ChromaIntegrationTests. Builds of the other targets don't need it. Wrap only the build,
# then run the tests with --skip-build so the next build can start. Measurements have their own lock,
# bench-lock.sh: never hold both, or two runs can wait for each other.
#
# Nested calls (CHROMA_BUILD_LOCKED=1) run directly. CHROMA_BUILD_LOCK overrides the lock file; the default is
# shared by every worktree. Gives up with status 75 after waiting two hours.
set -euo pipefail
if (( ! $# )); then
  echo "Usage: scripts/build-lock.sh <command> [args…]" >&2
  exit 2
fi
LOCK="${CHROMA_BUILD_LOCK:-/tmp/chroma-build.lock}"
if [[ "${CHROMA_BUILD_LOCKED:-}" == 1 ]]; then exec "$@"; fi
export CHROMA_BUILD_LOCKED=1
if ! lockf -k -s -t 0 "$LOCK" true 2>/dev/null; then
  echo "build-lock: waiting for another integration build to finish ($LOCK)…" >&2
  # Says how long it waited, so the wait can be told apart from the build.
  exec lockf -k -t 7200 "$LOCK" /bin/zsh -fc \
    'echo "build-lock: waited $(( $(date +%s) - $1 )) s." >&2; shift; exec "$@"' build-lock "$(date +%s)" "$@"
fi
exec lockf -k -t 7200 "$LOCK" "$@"
