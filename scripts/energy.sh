#!/bin/zsh
# Energy/CPU/wakeups of one process you own over a window. See scripts/energy.swift.
#   scripts/energy.sh <pid> <seconds> [label]
set -euo pipefail
ROOT="${0:A:h:h}"
BIN="$ROOT/.build/energy-meter"
if [[ ! -x "$BIN" || "$ROOT/scripts/energy.swift" -nt "$BIN" ]]; then
  mkdir -p "$ROOT/.build"
  swiftc -O -o "$BIN" "$ROOT/scripts/energy.swift"
fi
exec "$BIN" "$@"
