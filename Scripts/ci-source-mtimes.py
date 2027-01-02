#!/usr/bin/env python3
"""Let a restored SwiftPM build cache stay incremental across checkouts.

SwiftPM and swift-driver decide what to rebuild from modification times, and a fresh checkout gives
every file a new one, so a restored .build used to recompile every project file. `save` records the
content hash and modification time of each tracked source in the build directory. `restore` gives a
file its recorded time back only when its content is identical; a changed or new file gets the
current time, which no cached build has seen, and is rebuilt.

  ci-source-mtimes.py save|restore [--build-dir .build]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import subprocess
import sys

MANIFEST = "ci-source-mtimes.json"
# Everything SwiftPM reads. Scripts, docs and the like are not build inputs.
INPUTS = ("Package.swift", "Package.resolved", "Packages", "Sources", "Tests")


def tracked_files(root: pathlib.Path) -> list[pathlib.Path]:
    listing = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *INPUTS], check=True, capture_output=True
    ).stdout
    paths = [root / os.fsdecode(name) for name in listing.split(b"\0") if name]
    return [path for path in paths if path.is_file() and not path.is_symlink()]


def _digest(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(root: pathlib.Path, build_dir: pathlib.Path) -> int:
    entries = {
        path.relative_to(root).as_posix(): [_digest(path), path.stat().st_mtime_ns] for path in tracked_files(root)
    }
    (build_dir / MANIFEST).write_text(json.dumps(entries), encoding="utf-8")
    print(f"recorded {len(entries)} source times")
    return 0


def restore(root: pathlib.Path, build_dir: pathlib.Path) -> int:
    manifest = build_dir / MANIFEST
    try:
        entries = json.loads(manifest.read_text(encoding="utf-8"))
    except FileNotFoundError:
        print("no recorded source times; the next build compiles everything")
        return 0
    files = tracked_files(root)
    restored = 0
    for path in files:
        recorded = entries.get(path.relative_to(root).as_posix())
        if recorded is not None and recorded[0] == _digest(path):
            os.utime(path, ns=(path.stat().st_atime_ns, recorded[1]))
            restored += 1
        else:
            os.utime(path)
    print(f"{restored} of {len(files)} sources unchanged since the cached build")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("save", "restore"))
    parser.add_argument("--build-dir", type=pathlib.Path, default=pathlib.Path(".build"))
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path.cwd())
    args = parser.parse_args(argv)
    action = save if args.command == "save" else restore
    return action(args.root.resolve(), args.build_dir.resolve())


if __name__ == "__main__":
    sys.exit(main())
