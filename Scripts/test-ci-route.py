#!/usr/bin/env python3
"""Tests for Scripts/ci-route.py and the routing contract of .github/workflows/ci.yml."""

from __future__ import annotations

import importlib.util
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("ci_route", ROOT / "Scripts/ci-route.py")
assert SPEC is not None and SPEC.loader is not None
ROUTE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ROUTE)

# Branch protection on main requires these checks by name. Renaming a job here without changing
# the protection rule leaves every pull request waiting for a check that never reports.
REQUIRED_CHECKS = {
    "Build & test (macOS 15)",
    "Build & test (Xcode 27)",
    "Package .app",
    "Repo hygiene & Swift lint",
    "Release benchmarks (Xcode 27, PR paired gate)",
    "Release benchmarks (PR extended gate)",
    "Release benchmarks (Xcode 27, Markdown gate)",
    "Markdown conformance scorecard",
}


def gates(profile: str, *paths: str, **kwargs) -> set[str]:
    decision = ROUTE.route(profile, list(paths), **kwargs)
    return {gate for gate, needed in decision["gates"].items() if needed}


class RoutePolicyTests(unittest.TestCase):
    def test_ordinary_change_runs_only_the_always_on_jobs(self):
        self.assertEqual(gates("presubmit", "Sources/ExpanderEngine/Voice/VoiceSession.swift", "README.md"), set())

    def test_pipeline_change_runs_every_paired_and_blocking_gate(self):
        for path in (".github/workflows/ci.yml", "Scripts/ci-route.py"):
            self.assertEqual(gates("presubmit", path), set(ROUTE.GATES) - {"benchmark_full"}, path)

    def test_manifest_change_runs_both_other_build_configurations(self):
        self.assertEqual(gates("presubmit", "Package.swift"), {"macos15", "package"})

    def test_keystroke_path_keeps_its_pre_merge_benchmark(self):
        for path in (
            "Sources/ExpanderEngine/Matching/AbbreviationMatcher.swift",
            "Sources/ExpanderEngine/Engine/EventTapEngine+TapCallback.swift",
            "Sources/ExpanderEngine/Engine/ErasePlan.swift",
        ):
            self.assertEqual(gates("presubmit", path), {"benchmark_pr"}, path)

    def test_markdown_change_runs_its_scorecard_and_benchmark(self):
        path = "Sources/ExpanderEngine/Engine/MarkdownRichTextCompiler.swift"
        self.assertEqual(gates("presubmit", path), {"markdown_eval", "benchmark_markdown"})
        self.assertEqual(gates("presubmit", "docs/USER_GUIDE.md"), {"markdown_eval"})

    def test_version_conditional_code_runs_macos_15(self):
        path = "Sources/ExpanderEngine/AI/Example.swift"
        # A `#if` around the whole file counts wherever the edit is; `#available` only near it.
        self.assertEqual(
            gates("presubmit", path, contents={path: "#if canImport(FoundationModels)\n"}), {"macos15"}
        )
        self.assertEqual(gates("presubmit", path, contents={path: "if #available(macOS 26, *) {"}), set())
        for text in ("if #available(macOS 26, *) {", "@available(macOS 15.0, *)", "#unavailable(macOS 27)"):
            self.assertEqual(gates("presubmit", path, edits={path: text}), {"macos15"}, text)
        self.assertEqual(gates("presubmit", path, edits={path: "@available(macOS 14, *)"}), set())

    def test_debug_conditional_code_runs_the_release_build(self):
        path = "Sources/DevTypeAppCore/Example.swift"
        for text in ("#if DEBUG", "#if !DEBUG", "#if DEBUG || DEVTYPE_BENCH_ONLY"):
            self.assertEqual(gates("presubmit", path, edits={path: text}), {"package"}, text)

    def test_label_adds_every_benchmark_gate_and_suite(self):
        decision = ROUTE.route("presubmit", ["README.md"], labeled=True)
        self.assertEqual({g for g, v in decision["gates"].items() if v}, set(ROUTE.BENCHMARK_GATES))
        self.assertEqual(len(decision["suites"]), 9)

    def test_full_profile_runs_everything_and_routes_suites_by_the_batch(self):
        path = "Sources/ExpanderEngine/Voice/VoiceSession.swift"
        decision = ROUTE.route("full", [path])
        self.assertTrue(all(decision["gates"].values()))
        self.assertIn("VoiceStreamingBenchmarkTests", decision["suites"])
        self.assertNotIn("PaletteSearchBenchmarkTests", decision["suites"])

    def test_paired_gates_need_a_base_commit(self):
        self.assertEqual(gates("full", has_base=False), set(ROUTE.GATES) - set(ROUTE.PAIRED_GATES))

    def test_merge_and_perf_profiles(self):
        self.assertEqual(gates("merge", "Package.swift"), set())
        self.assertEqual(gates("perf", "README.md"), set(ROUTE.BENCHMARK_GATES))

    def test_exact_paths_in_the_policy_exist(self):
        """A renamed file must not silently drop out of routing."""
        for patterns in (ROUTE.EVERYTHING, *ROUTE.GATE_PATHS.values()):
            for pattern in patterns:
                if "*" not in pattern:
                    self.assertTrue((ROOT / pattern).is_file(), pattern)
                elif not pattern.startswith("*"):
                    self.assertTrue(any(ROOT.glob(pattern)), pattern)


class RouteCommandTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="devtype-ci-route-")
        self.addCleanup(self._tmp.cleanup)
        self.repo = Path(self._tmp.name) / "repo"
        (self.repo / "Scripts").mkdir(parents=True)
        for name in ("ci-route.py", "route-benchmark-suites.py"):
            (self.repo / "Scripts" / name).write_bytes((ROOT / "Scripts" / name).read_bytes())
        self.git("init", "-q")
        self.matcher = self.repo / "Sources/ExpanderEngine/Matching/Old.swift"
        self.matcher.parent.mkdir(parents=True)
        self.matcher.write_text("let a = 1\n")
        self.commit()

    def git(self, *args: str) -> str:
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
        return subprocess.run(
            ["git", "-C", str(self.repo), *identity, *args], check=True, capture_output=True, text=True
        ).stdout

    def commit(self) -> None:
        self.git("add", "-A")
        self.git("commit", "-qm", "change")

    def run_route(self, *args: str) -> tuple[int, dict[str, str]]:
        output = self.repo.parent / "output"
        output.write_text("")
        code = subprocess.run(
            ["python3", str(self.repo / "Scripts/ci-route.py"), *args, "--github-output", str(output)],
            capture_output=True, text=True, check=False,
        ).returncode
        return code, dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_moving_a_file_out_of_a_routed_directory_still_routes(self):
        self.git("mv", "Sources/ExpanderEngine/Matching/Old.swift", "Sources/New.swift")
        self.commit()
        code, out = self.run_route("--profile", "presubmit", "--base", "HEAD^")
        self.assertEqual(code, 0)
        self.assertEqual(out["benchmark_pr"], "true")
        self.assertEqual(out["package"], "false")

    def test_reads_conditional_code_from_the_diff(self):
        (self.repo / "Sources/Gated.swift").write_text("#if DEBUG\nlet b = 2\n#endif\n")
        self.commit()
        _, out = self.run_route("--profile", "presubmit", "--base", "HEAD^")
        self.assertEqual(out["package"], "true")
        self.assertEqual(out["benchmark_pr"], "false")

    def test_failure_prints_no_decision_so_every_gate_runs(self):
        code, out = self.run_route("--profile", "presubmit", "--base", "0" * 40)
        self.assertNotEqual(code, 0)
        self.assertEqual(out, {})
        self.assertNotEqual(self.run_route("--profile", "presubmit")[0], 0)


class WorkflowContractTests(unittest.TestCase):
    def setUp(self):
        text = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.trigger, body = text.split("\njobs:\n", 1)
        parts = re.split(r"^  ([\w-]+):\n", body, flags=re.M)[1:]
        self.jobs = {
            name: job.split("\n    steps:\n", 1)[0] for name, job in zip(parts[::2], parts[1::2])
        }

    def test_every_required_check_still_has_a_job_with_a_literal_name(self):
        names = {m.group(1) for job in self.jobs.values() if (m := re.search(r"^    name: (.+)$", job, re.M))}
        self.assertLessEqual(REQUIRED_CHECKS, names)

    def test_core_jobs_cannot_be_skipped_by_the_router(self):
        """A job skipped by its `if` satisfies branch protection, so these two must not be routed."""
        for name in ("test", "lint"):
            self.assertNotRegex(self.jobs[name], r"(?m)^    needs:", name)
            self.assertIn("    if: inputs.profile != 'perf'\n", self.jobs[name])

    def test_required_routed_jobs_run_unless_the_router_said_false(self):
        for name, output in {
            "test-macos-15": "macos15",
            "package": "package",
            "markdown-eval": "markdown_eval",
            "benchmark-pr": "benchmark_pr",
            "benchmark-markdown": "benchmark_markdown",
        }.items():
            self.assertIn("needs: [route]", self.jobs[name], name)
            self.assertIn("!cancelled() &&", self.jobs[name], name)
            self.assertIn(f"needs.route.outputs.{output} != 'false'", self.jobs[name], name)

    def test_no_job_outlives_a_cancelled_run(self):
        """One always() job left queued in a superseded run keeps the next push's run pending."""
        for name, job in self.jobs.items():
            self.assertNotRegex(job, r"(?m)^(?!\s*#).*always\(\)", name)
        gate = self.jobs["benchmark-pr-extended-gate"]
        self.assertIn("!cancelled() &&", gate)
        self.assertIn("needs.route.outputs.benchmark_extended != 'false'", gate)

    def test_build_cache_changes_run_every_gate(self):
        """A wrong restored build could pass a broken change, so nothing may be skipped for these."""
        for path in (
            ".github/actions/swift-build-cache/action.yml",
            ".github/actions/save-swift-build-cache/action.yml",
            "Scripts/ci-source-mtimes.py",
        ):
            self.assertTrue((ROOT / path).is_file(), path)
            self.assertTrue(any(ROUTE.fnmatch.fnmatchcase(path, glob) for glob in ROUTE.EVERYTHING), path)

    def test_route_job_exports_every_gate(self):
        for output in (*ROUTE.GATES, "suites"):
            self.assertIn(f"      {output}: ${{{{ steps.route.outputs.{output} }}}}", self.jobs["route"])

    def test_labels_do_not_restart_required_checks(self):
        self.assertIn("types: [opened, synchronize, reopened]", self.trigger)
        label = (ROOT / ".github/workflows/pr-benchmarks.yml").read_text(encoding="utf-8")
        self.assertIn("types: [labeled]", label)
        self.assertIn("profile: perf", label)

    def test_postsubmit_runs_the_full_profile_against_the_last_green_batch(self):
        postsubmit = (ROOT / ".github/workflows/postsubmit.yml").read_text(encoding="utf-8")
        self.assertIn("uses: ./.github/workflows/ci.yml", postsubmit)
        self.assertIn("profile: full", postsubmit)
        self.assertIn("base: ${{ needs.plan.outputs.base }}", postsubmit)
        self.assertIn("cancel-in-progress: false", postsubmit)


if __name__ == "__main__":
    unittest.main()
