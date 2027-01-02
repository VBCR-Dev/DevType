#!/usr/bin/env python3
"""Decide which routed CI gates a run of .github/workflows/ci.yml needs.

macOS runner minutes are the bottleneck, so each gate runs at the tier where it pays for itself:

  presubmit  every pull request push. `Build & test (Xcode 27)` and `Repo hygiene & Swift lint`
             always run and are not routed here, so no routing bug can skip them. The other
             gates run only when the change can plausibly break what they alone check.
  merge      every push to main. Nothing beyond the two always-on jobs.
  full       postsubmit batches, release tags and manual runs. Every gate.
  perf       the `run-benchmarks` label. Only the benchmark gates.

What presubmit leaves out is checked by postsubmit.yml, once per batch of merges instead of once
per push, and again in full before a release.

Fails open towards running: ci.yml runs a gate unless this script printed exactly `false` for it,
so a crash here costs minutes, never coverage.
"""

from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

GATES: tuple[str, ...] = (
    "macos15",
    "package",
    "markdown_eval",
    "benchmark_pr",
    "benchmark_extended",
    "benchmark_markdown",
    "benchmark_full",
    "resource_metrics",
)
BENCHMARK_GATES = ("benchmark_pr", "benchmark_extended", "benchmark_markdown", "benchmark_full", "resource_metrics")
# These compare a base commit with the head, so they need one.
PAIRED_GATES = ("benchmark_pr", "benchmark_extended")
PROFILES = ("presubmit", "merge", "full", "perf")

# A change to the pipeline itself runs every gate.
EVERYTHING = (
    ".github/workflows/ci.yml",
    ".github/actions/*swift-build-cache/*",
    "Scripts/ci-source-mtimes.py",
    "Scripts/ci-route.py",
)

_MANIFEST = ("Package.swift", "Package.resolved")
_MARKDOWN_SOURCES = (
    "Package.resolved",  # pins swift-markdown
    "*Markdown*.swift",
    "*Mermaid*.swift",
    "Sources/DevTypeAppCore/Resources/MarkdownPreview/*",
)
_BENCHMARK_HARNESS = (
    "Scripts/run-benchmarks.sh",
    "Scripts/run-benchmark-gate.py",
    "Scripts/check-benchmark-baseline.py",
    "Scripts/route-benchmark-suites.py",
    "docs/benchmarks/hosted-macos-26-baseline.json",
    "Tests/BenchmarkTestSupport/*",
    "Tests/DevTypeBenchmarkTests/*",
)

# fnmatch patterns: `*` also crosses `/`.
GATE_PATHS: dict[str, tuple[str, ...]] = {
    "macos15": (
        *_MANIFEST,
        "Packages/*",
        "*.xcassets/*",
        "Scripts/compile-asset-catalogs.sh",
        "Scripts/test.sh",
    ),
    "package": (
        *_MANIFEST,
        "Packages/*",
        "Resources/*",
        "*.xcassets/*",
        "Sources/DevTypeApp/*",
        "Sources/DevTypeLLMWorker/*",
        "Scripts/package-*",
        "Scripts/signing-identity.sh",
        "Scripts/toolchain-stamp.sh",
        "Scripts/compile-asset-catalogs.sh",
        "Scripts/verify-packaged-bundle.sh",
        "Scripts/verify-stamped-version.sh",
    ),
    "markdown_eval": (
        *_MARKDOWN_SOURCES,
        "Sources/MarkdownEval*",
        "Eval/markdown-baseline.json",
        "Eval/external-docs/*",
        "docs/*.md",
    ),
    "benchmark_markdown": (*_MARKDOWN_SOURCES, *_BENCHMARK_HARNESS),
    # The keystroke path: slow here means lag or dropped keys in every app, so it stays pre-merge.
    "benchmark_pr": (
        *_BENCHMARK_HARNESS,
        "Sources/ExpanderEngine/Matching/*",
        "Sources/ExpanderEngine/Engine/EventTap*",
        "Sources/ExpanderEngine/Engine/Erase*",
    ),
    "benchmark_extended": _BENCHMARK_HARNESS,
    "benchmark_full": (),
    "resource_metrics": (
        "ResourceMetrics.xctestplan",
        "Tests/ResourceMetricsBaselines.json",
        "Scripts/run-resource-metrics.sh",
        "Scripts/extract-xctmetrics.py",
        ".github/workflows/resource-metrics.yml",
    ),
}

# Code the Xcode 27 debug build never compiles needs the configuration that does: Xcode 16.4 for
# the first gate, a release build for the second. A `#if` around a whole file can sit far from the
# edit, so FILE_MARKERS search the whole changed file; EDIT_MARKERS search only near the edit.
FILE_MARKERS: dict[str, re.Pattern[str]] = {
    "macos15": re.compile(r"canImport\(FoundationModels\)|#(?:else)?if !?(?:compiler|swift)\("),
}
EDIT_MARKERS: dict[str, re.Pattern[str]] = {
    "macos15": re.compile(r"[#@](?:un)?available\(macOS (?:1[5-9]|2\d)"),
    "package": re.compile(r"#(?:else)?if .*\bDEBUG\b"),
}
EDIT_CONTEXT_LINES = 20


def _load_suite_router():
    spec = importlib.util.spec_from_file_location(
        "route_benchmark_suites", ROOT / "Scripts/route-benchmark-suites.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load Scripts/route-benchmark-suites.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _matches(path: str, patterns: tuple[str, ...]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def route(
    profile: str,
    paths: list[str],
    *,
    contents: dict[str, str] | None = None,
    edits: dict[str, str] | None = None,
    has_base: bool = True,
    labeled: bool = False,
) -> dict[str, object]:
    """Return {"gates": {gate: bool}, "suites": [...], "reasons": {gate: why}}.

    For each changed Swift path, `contents` holds its text before and after the change, and
    `edits` its diff with EDIT_CONTEXT_LINES of context.
    """
    if profile not in PROFILES:
        raise ValueError(f"unknown profile {profile!r}")
    reasons: dict[str, str] = {}
    all_suites = labeled or profile == "perf"

    if profile == "full":
        reasons = {gate: "full profile" for gate in GATES}
    elif profile == "perf":
        reasons = {gate: "perf profile" for gate in BENCHMARK_GATES}
    elif profile == "presubmit":
        shared = next((path for path in paths if _matches(path, EVERYTHING)), None)
        all_suites = all_suites or shared is not None
        for gate in GATES:
            if gate == "benchmark_full":
                continue  # advisory and unpaired; never worth a pull request's time by path
            if shared is not None:
                reasons[gate] = shared
                continue
            hit = next((path for path in paths if _matches(path, GATE_PATHS[gate])), None)
            for markers, texts in ((FILE_MARKERS, contents), (EDIT_MARKERS, edits)):
                if hit is None and gate in markers:
                    hit = next((p for p, text in (texts or {}).items() if markers[gate].search(text)), None)
            if hit is not None:
                reasons[gate] = hit
        if labeled:
            for gate in BENCHMARK_GATES:
                reasons.setdefault(gate, "run-benchmarks label")

    if not has_base:
        for gate in PAIRED_GATES:
            reasons.pop(gate, None)

    suites: list[str] = []
    if "benchmark_extended" in reasons:
        decision = _load_suite_router().route_paths(paths, all_suites=all_suites)
        suites = list(decision["suites"])
        if not suites:
            del reasons["benchmark_extended"]

    return {
        "gates": {gate: gate in reasons for gate in GATES},
        "suites": suites,
        "reasons": reasons,
    }


def _git(*args: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", "-C", str(ROOT), *args], capture_output=True, text=True, errors="replace", check=False
    )
    if result.returncode != 0:
        if check:
            raise RuntimeError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
        return ""
    return result.stdout


def changed_files(base: str, head: str) -> tuple[list[str], dict[str, str], dict[str, str]]:
    """Paths changed since the merge base, plus `contents` and `edits` as route() takes them."""
    merge_base = _git("merge-base", base, head).strip()
    # --no-renames lists both sides of a move, so a file leaving a routed directory still routes.
    listing = _git("diff", "--name-only", "--no-renames", "-z", merge_base, head)
    paths = [path for path in listing.split("\0") if path]
    contents: dict[str, str] = {}
    edits: dict[str, str] = {}
    for path in paths:
        if path.endswith(".swift"):
            # One side does not exist when a file is added or deleted.
            contents[path] = "".join(_git("show", f"{ref}:{path}", check=False) for ref in (merge_base, head))
            edits[path] = _git(
                "diff", "--no-renames", f"-U{EDIT_CONTEXT_LINES}", merge_base, head, "--", f":(literal){path}"
            )
    return paths, contents, edits


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--profile", required=True, choices=PROFILES)
    parser.add_argument("--base", default="", help="Commit to compare with; empty when there is none.")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--labeled", action="store_true", help="The PR carries the run-benchmarks label.")
    parser.add_argument("--github-output", type=pathlib.Path)
    parser.add_argument("--summary", type=pathlib.Path, help="Append a Markdown table of the decision.")
    args = parser.parse_args(argv)

    paths: list[str] = []
    contents: dict[str, str] = {}
    edits: dict[str, str] = {}
    if args.base:
        paths, contents, edits = changed_files(args.base, args.head)
    elif args.profile == "presubmit":
        parser.error("--profile presubmit needs --base")

    decision = route(
        args.profile,
        paths,
        contents=contents,
        edits=edits,
        has_base=bool(args.base),
        labeled=args.labeled,
    )
    gates: dict[str, bool] = decision["gates"]
    if args.github_output is not None:
        with args.github_output.open("a", encoding="utf-8") as handle:
            for gate, needed in gates.items():
                handle.write(f"{gate}={'true' if needed else 'false'}\n")
            handle.write(f"suites={','.join(decision['suites'])}\n")
            handle.write(f"base={args.base}\n")
    if args.summary is not None:
        with args.summary.open("a", encoding="utf-8") as handle:
            handle.write(f"### CI routing: `{args.profile}` ({len(paths)} changed files)\n\n")
            handle.write("| Gate | Runs | Why |\n|---|---|---|\n")
            for gate, needed in gates.items():
                why = decision["reasons"].get(gate, "checked in the next postsubmit batch")
                why = why.replace("|", "\\|").replace("`", "")
                handle.write(f"| {gate} | {'yes' if needed else 'no'} | `{why}` |\n")
    print(json.dumps(decision, indent=2))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1) from exc
