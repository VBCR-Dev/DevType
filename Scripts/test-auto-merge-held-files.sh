#!/usr/bin/env bash
# Workflow contract test for HELD_FILES in .github/workflows/auto-merge.yml.
# Verifies that Swift manifests/lockfiles, CI tool pins, Homebrew casks, and
# .github/ paths stay held for manual owner merge while normal source, test,
# and doc paths remain eligible for auto-merge.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${ROOT}/.github/workflows/auto-merge.yml"

if [[ ! -f "${WORKFLOW}" ]]; then
  echo "FAIL: missing workflow file: ${WORKFLOW}" >&2
  exit 1
fi

HELD_FILES="$(
  awk -v q="'" '
    $1 == "HELD_FILES:" {
      line = $0
      sub(/^[[:space:]]*HELD_FILES:[[:space:]]*/, "", line)
      sub(/[[:space:]]*$/, "", line)
      if (substr(line, 1, 1) == q && substr(line, length(line), 1) == q) {
        print substr(line, 2, length(line) - 2)
        exit
      }
    }
  ' "${WORKFLOW}"
)"

if [[ -z "${HELD_FILES}" ]]; then
  echo "FAIL: could not extract HELD_FILES regex from ${WORKFLOW}" >&2
  exit 1
fi

PASS=0
FAIL=0

assert_held() {
  local path="$1"
  local hit
  hit="$(grep -E -m1 -- "${HELD_FILES}" <<< "${path}" || true)"
  if [[ -n "${hit}" ]]; then
    echo "ok: held '${path}'"
    PASS=$((PASS + 1))
  else
    echo "FAIL: expected HELD_FILES to match '${path}' (regex: ${HELD_FILES})" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_not_held() {
  local path="$1"
  local hit
  hit="$(grep -E -m1 -- "${HELD_FILES}" <<< "${path}" || true)"
  if [[ -z "${hit}" ]]; then
    echo "ok: not held '${path}'"
    PASS=$((PASS + 1))
  else
    echo "FAIL: expected HELD_FILES not to match '${path}' (matched: ${hit})" >&2
    FAIL=$((FAIL + 1))
  fi
}

for held_path in \
  "Package.swift" \
  "Package.resolved" \
  "Packages/LocalLLMRuntime/Package.swift" \
  "Scripts/swift-lint-tools.env" \
  "Scripts/ruff-tool.env" \
  "Casks/devtype.rb" \
  ".github/workflows/ci.yml" \
  ".github/workflows/auto-merge.yml"; do
  assert_held "${held_path}"
done

for allowed_path in \
  "Sources/ExpanderEngine/Engine/TextInjectionPipeline.swift" \
  "Sources/ExpanderEngine/Models/LibraryPackage.swift" \
  "Tests/ExpanderEngineTests/SourceContractTests.swift" \
  "README.md" \
  "Sources/Package.swift.bak" \
  "Scripts/ci-hygiene.sh" \
  "Scripts/nested/tool.env" \
  "Casks/README.md"; do
  assert_not_held "${allowed_path}"
done

# Verify multi-line file lists (such as filename + previous_filename on renames)
# match the held path just like auto-merge.yml's hold_reason().
rename_names="$(printf '%s\n%s\n' "Sources/Moved.swift" "Packages/LocalLLMRuntime/Package.swift")"
rename_hit="$(grep -E -m1 -- "${HELD_FILES}" <<< "${rename_names}" || true)"
if [[ "${rename_hit}" == "Packages/LocalLLMRuntime/Package.swift" ]]; then
  echo "ok: multi-line rename list holds previous_filename '${rename_hit}'"
  PASS=$((PASS + 1))
else
  echo "FAIL: expected multi-line rename list to match 'Packages/LocalLLMRuntime/Package.swift' (got: '${rename_hit}')" >&2
  FAIL=$((FAIL + 1))
fi

echo "auto-merge-held-files tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
