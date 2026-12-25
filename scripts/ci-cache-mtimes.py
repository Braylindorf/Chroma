#!/usr/bin/env python3
"""Preserve file mtimes across ephemeral CI checkouts for incremental SwiftPM builds.

`actions/checkout` assigns every checked-out file the current timestamp, which forces
Swift's build system to recompile unchanged files even when `.build` is restored from
cache. This script records `(sha256, mtime_ns, path)` for all build inputs before the
cache is saved, and restores the cached mtime for every file whose content hash still
matches after checkout. Modified or newly added files keep their fresh checkout mtime.
"""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
from pathlib import Path

INPUT_ROOTS = ("Package.swift", "Package.resolved", "Sources", "Tests", "Resources", "Design")


def list_input_files(repo: Path) -> list[str]:
    if (repo / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(repo), "ls-files", "-z", "--", *INPUT_ROOTS],
            check=True,
            capture_output=True,
        )
        return sorted(p.decode("utf-8") for p in proc.stdout.split(b"\0") if p)

    files: list[str] = []
    for entry in INPUT_ROOTS:
        target = repo / entry
        if target.is_file() and not target.is_symlink():
            files.append(entry)
        elif target.is_dir():
            for root, _, names in os.walk(target):
                for name in names:
                    path = Path(root) / name
                    if path.is_file() and not path.is_symlink():
                        files.append(path.relative_to(repo).as_posix())
    return sorted(files)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def save_manifest(repo: Path, manifest: Path) -> int:
    rows: list[str] = []
    for rel in list_input_files(repo):
        path = repo / rel
        if not path.is_file() or path.is_symlink():
            continue
        stat = path.stat()
        rows.append(f"{sha256_file(path)}\t{stat.st_mtime_ns}\t{rel}\n")

    manifest.parent.mkdir(parents=True, exist_ok=True)
    tmp = manifest.with_name(f"{manifest.name}.tmp.{os.getpid()}")
    tmp.write_text("".join(rows), encoding="utf-8")
    os.replace(tmp, manifest)
    print(f"Saved mtimes for {len(rows)} files to {manifest}")
    return 0


def restore_manifest(repo: Path, manifest: Path) -> int:
    if not manifest.is_file():
        print(f"No cached mtime manifest at {manifest}; building cold.")
        return 0

    cached: dict[str, tuple[str, int]] = {}
    for line in manifest.read_text(encoding="utf-8").splitlines():
        parts = line.split("\t", 2)
        if len(parts) != 3:
            continue
        digest, mtime_text, rel = parts
        try:
            cached[rel] = (digest, int(mtime_text))
        except ValueError:
            continue

    restored = 0
    changed = 0
    for rel in list_input_files(repo):
        path = repo / rel
        if not path.is_file() or path.is_symlink():
            continue
        entry = cached.get(rel)
        if entry is not None and sha256_file(path) == entry[0]:
            mtime_ns = entry[1]
            os.utime(path, ns=(mtime_ns, mtime_ns))
            restored += 1
        else:
            changed += 1

    print(f"Restored mtimes for {restored} unchanged files ({changed} changed or new).")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in ("save", "restore"):
        print("Usage: scripts/ci-cache-mtimes.py <save|restore> <manifest>", file=sys.stderr)
        return 2
    action = argv[1]
    manifest = Path(argv[2]).resolve()
    repo = Path.cwd().resolve()
    if action == "save":
        return save_manifest(repo, manifest)
    return restore_manifest(repo, manifest)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
