#!/bin/zsh
# Runs a command while holding Chroma's machine-wide measurement lock, so benchmark, probe and energy
# runs from parallel worktrees never overlap and pollute each other's numbers. Builds don't need it.
#
#   scripts/bench-lock.sh <command> [args…]
#
# bench.sh, bench-app.sh and probe.sh take the lock themselves. Nested calls (CHROMA_BENCH_LOCKED=1)
# run directly. CHROMA_BENCH_LOCK overrides the lock file; the default is shared by every worktree.
set -euo pipefail
LOCK="${CHROMA_BENCH_LOCK:-/tmp/chroma-bench.lock}"
if [[ "${CHROMA_BENCH_LOCKED:-}" == 1 ]]; then exec "$@"; fi
if ! lockf -s -t 0 "$LOCK" true 2>/dev/null; then
  echo "bench-lock: waiting for another measurement run to finish ($LOCK)…" >&2
fi
export CHROMA_BENCH_LOCKED=1
exec lockf -s -t 7200 "$LOCK" "$@"
