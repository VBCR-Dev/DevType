#!/usr/bin/env bash
# The macOS 15 cache restore prefix must not match an Xcode 27 cache key.
# runner.os is "macOS" for both images; this suite locks the label-scoped id.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ci-cache-key.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/ci-cache-key.sh" "${TMP_ROOT}"

expect_ok "macos-15 id" macos-15 16.4
expect_ok "xcode-27 id" xcode-27 27.3
expect_ok "patch xcode version" xcode-27 27.3.0
expect_fail "retired runner" macos-14 15.4
expect_fail "unpinned runner" macos-26 26.0
expect_fail "runner.os label" macOS 27.0
expect_fail "empty xcode version" macos-15 ""
expect_fail "non-numeric xcode version" macos-15 "16.4;rm"
expect_fail "missing argument" macos-15

id15="$("${ROOT}/Scripts/ci-cache-key.sh" macos-15 16.4)"
id27="$("${ROOT}/Scripts/ci-cache-key.sh" xcode-27 27.3)"
if [[ "${id15}" != "devtype-build-macos-15-xcode16.4" ]]; then
  echo "FAIL: macos-15 id was ${id15}" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: macos-15 id spelling"
  PASS=$((PASS + 1))
fi
if [[ "${id27}" != "devtype-build-xcode-27-xcode27.3" ]]; then
  echo "FAIL: xcode-27 id was ${id27}" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: xcode-27 id spelling"
  PASS=$((PASS + 1))
fi

key27="${id27}-abc123"
prefix15="${id15}-"
if [[ "${key27}" == "${prefix15}"* ]]; then
  echo "FAIL: macOS 15 restore prefix matches an Xcode 27 key" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: macOS 15 prefix misses Xcode 27 keys"
  PASS=$((PASS + 1))
fi
key15="${id15}-abc123"
prefix27="${id27}-"
if [[ "${key15}" == "${prefix27}"* ]]; then
  echo "FAIL: Xcode 27 restore prefix matches a macOS 15 key" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: Xcode 27 prefix misses macOS 15 keys"
  PASS=$((PASS + 1))
fi

action="${ROOT}/.github/actions/swift-build-cache/action.yml"
if ! grep -q 'Scripts/ci-cache-key.sh' "${action}"; then
  echo "FAIL: swift-build-cache action does not derive its key from ci-cache-key.sh" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: cache action uses ci-cache-key.sh"
  PASS=$((PASS + 1))
fi
# Scripts fall back to /Applications/Xcode.app when DEVELOPER_DIR is unset, so selecting an Xcode
# without exporting it would build with one version and test with another.
if ! grep -q 'echo "DEVELOPER_DIR=.*GITHUB_ENV' "${action}"; then
  echo "FAIL: swift-build-cache does not export DEVELOPER_DIR to later steps" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: cache action exports DEVELOPER_DIR"
  PASS=$((PASS + 1))
fi
if grep -n '/Applications/Xcode\.app/Contents' "${action}"; then
  echo "FAIL: swift-build-cache selects the image default instead of a pinned Xcode" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: cache action pins Xcode by version"
  PASS=$((PASS + 1))
fi
if grep -nE '^[^#]*macos-(14|26)$' "${ROOT}"/.github/workflows/*.yml; then
  echo "FAIL: a hosted job still targets a retired or unpinned runner label" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: hosted jobs target pinned runner labels"
  PASS=$((PASS + 1))
fi
if grep -n 'runner\.os' "${action}" "${ROOT}/.github/workflows/ci.yml" "${ROOT}/.github/workflows/release.yml"; then
  echo "FAIL: a workflow still keys the cache on runner.os" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: workflows do not key the cache on runner.os"
  PASS=$((PASS + 1))
fi
if grep -nE 'actions/cache(/(save|restore))?@' "${ROOT}/.github/workflows/ci.yml" "${ROOT}/.github/workflows/release.yml"; then
  echo "FAIL: a workflow inlines actions/cache; the key must stay in swift-build-cache" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: workflows do not inline actions/cache"
  PASS=$((PASS + 1))
fi
macos15_job="$(sed -n '/runs-on: macos-15$/,/^  [a-z-]*:$/p' "${ROOT}/.github/workflows/ci.yml")"
if ! grep -q 'runner: macos-15$' <<< "${macos15_job}"; then
  echo "FAIL: the macOS 15 job does not pass its own label into the cache action" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: the macOS 15 job passes its own label"
  PASS=$((PASS + 1))
fi
for wf in ci.yml release.yml; do
  if ! grep -q 'runner: xcode-27' "${ROOT}/.github/workflows/${wf}"; then
    echo "FAIL: ${wf} does not pin a xcode-27 cache scope" >&2
    FAIL=$((FAIL + 1))
  else
    echo "ok: ${wf} pins a xcode-27 cache scope"
    PASS=$((PASS + 1))
  fi
done

# A job that restores must never save, and only a clean run on main may save. Otherwise one bad or
# near-empty .build is handed to every later run.
save="${ROOT}/.github/actions/save-swift-build-cache/action.yml"
if grep -nE 'uses: actions/cache(/save)?@' "${action}"; then
  echo "FAIL: swift-build-cache can save a cache" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: swift-build-cache only restores"
  PASS=$((PASS + 1))
fi
if [[ "$(grep -c "if: github.ref == 'refs/heads/main' && github.event_name != 'push'" "${save}")" != 2 ]]; then
  echo "FAIL: save-swift-build-cache runs outside a clean run on main" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: only a clean run on main saves a cache"
  PASS=$((PASS + 1))
fi
if ! grep -qF "github.event_name == 'pull_request' || (github.event_name == 'push' && github.ref == 'refs/heads/main')" "${action}"; then
  echo "FAIL: swift-build-cache restores into a run that must build clean" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: postsubmit, manual and release runs build clean"
  PASS=$((PASS + 1))
fi
if grep -ln 'incremental:' "${ROOT}"/.github/workflows/*.yml | grep -v '/ci\.yml$'; then
  echo "FAIL: a workflow other than ci.yml restores the debug build cache" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: release and benchmark workflows do not restore a build"
  PASS=$((PASS + 1))
fi

harness_summary "ci cache key"
