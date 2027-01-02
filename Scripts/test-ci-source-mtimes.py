#!/usr/bin/env python3
"""Tests for ci-source-mtimes.py: only byte-identical files may look old to the build system."""

from __future__ import annotations

import contextlib
import io
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPTS))
TIMES = __import__("ci-source-mtimes")

BUILT = 1_700_000_000_123_456_789
CHECKOUT = 1_800_000_000_000_000_000


class SourceTimesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        (self.root / ".build").mkdir()
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        for name in ("Package.swift", "Sources/A/a.swift", "Sources/A/b.swift", "Tests/T/Fixtures/한 글.txt", "README.md"):
            self.write(name, "one", BUILT)
        self.run_command("save")

    def write(self, name: str, text: str, mtime: int) -> None:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        os.utime(path, ns=(mtime, mtime))
        subprocess.run(["git", "-C", str(self.root), "add", name], check=True)

    def run_command(self, command: str) -> str:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = TIMES.main([command, "--root", str(self.root), "--build-dir", str(self.root / ".build")])
        self.assertEqual(code, 0)
        return out.getvalue()

    def mtime(self, name: str) -> int:
        return (self.root / name).stat().st_mtime_ns

    def test_identical_files_get_their_built_time_back(self):
        for name in ("Package.swift", "Sources/A/a.swift", "Tests/T/Fixtures/한 글.txt"):
            os.utime(self.root / name, ns=(CHECKOUT, CHECKOUT))
        self.run_command("restore")
        for name in ("Package.swift", "Sources/A/a.swift", "Tests/T/Fixtures/한 글.txt"):
            self.assertEqual(self.mtime(name), BUILT, name)

    def test_changed_and_new_files_look_new_even_if_their_time_matches_the_build(self):
        self.write("Sources/A/b.swift", "two", BUILT)
        self.write("Sources/A/c.swift", "one", BUILT)
        self.assertIn("3 of 5 sources unchanged", self.run_command("restore"))
        for name in ("Sources/A/b.swift", "Sources/A/c.swift"):
            self.assertGreater(self.mtime(name), BUILT, name)

    def test_a_moved_file_is_rebuilt(self):
        subprocess.run(
            ["git", "-C", str(self.root), "mv", "Sources/A/a.swift", "Sources/A/z.swift"], check=True
        )
        self.run_command("restore")
        self.assertGreater(self.mtime("Sources/A/z.swift"), BUILT)

    def test_files_outside_the_build_inputs_are_left_alone(self):
        os.utime(self.root / "README.md", ns=(CHECKOUT, CHECKOUT))
        self.run_command("restore")
        self.assertEqual(self.mtime("README.md"), CHECKOUT)

    def test_without_a_cache_nothing_changes(self):
        (self.root / ".build" / TIMES.MANIFEST).unlink()
        os.utime(self.root / "Package.swift", ns=(CHECKOUT, CHECKOUT))
        self.run_command("restore")
        self.assertEqual(self.mtime("Package.swift"), CHECKOUT)


if __name__ == "__main__":
    unittest.main()
