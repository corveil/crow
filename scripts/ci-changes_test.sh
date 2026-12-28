#!/usr/bin/env bash
# Unit tests for scripts/ci-changes.sh: which ci.yml jobs a set of changed
# files turns on. The cases that matter most are the ones that must run
# everything.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-changes.sh"
pass=0
fail=0

# check NAME "swift universal desktop skills" FILE...
check() {
  local name=$1 expected=$2 actual
  shift 2
  actual="$(printf '%s\n' "$@" | bash "$SRC" --stdin | cut -d= -f2 | tr '\n' ' ' | sed 's/ $//')"
  if [ "$expected" = "$actual" ]; then
    pass=$((pass + 1))
    echo "  ok: $name"
  else
    fail=$((fail + 1))
    echo "  FAIL: $name"
    echo "    expected: [$expected]"
    echo "    actual:   [$actual]"
  fi
}

echo "fails open"
check "no files" "true full true true" ""
check "a path no rule knows" "true full true true" "newdir/thing.zig"
check "a doc in a folder no rule knows" "true full true true" "newdir/README.md"
check "a script no rule knows" "true full true true" "scripts/new-helper.sh"
check "a script test no rule knows" "true full true true" "scripts/new-helper_test.sh"
check "one unknown path among docs" "true full true true" "docs/architecture.md" "Crow.entitlements"
check "ci.yml" "true full true true" ".github/workflows/ci.yml"
check "this script" "true full true true" "scripts/ci-changes.sh"

echo "one area"
check "Swift source" "true arm64 false false" "Packages/CrowEngine/Sources/CrowEngine/X.swift"
check "a test fixture" "true arm64 false false" "Packages/CrowCore/Tests/CrowCoreTests/Fixtures/a.json"
check "a package manifest" "true full false false" "Packages/CrowDaemon/Package.swift"
check "the root manifest" "true full false false" "Package.swift"
check "release packaging" "true full false false" "scripts/package-release.sh"
check "a skill" "true none false true" "skills/crow-triage/triage.sh"
check "a skill twin" "true none false true" "Resources/crow-triage-SKILL.md.template"
check "desktop shell" "false none true false" "crow-desktop/src-tauri/src/lib.rs"
check "web UI, which WebSkinTests read" "true none false false" "Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/app.js"
check "web tests" "false none false false" "Packages/CrowDaemon/web-tests/row.test.js"
check "the runtime sidecar" "false none false false" "Packages/CrowDaemon/agent-runtime/bridge.mjs"
check "docs" "false none false false" "docs/architecture.md" "CHANGELOG.md"
check "an eval" "false none false false" "evals/crow-diagnose/graders/files-nothing.md"
check "the package build script" "true none false false" "scripts/swift-pkg.sh"
check "its test, which only Build & Test runs" "true none false false" "scripts/swift-pkg_real_test.sh"
check "a script only the lint and parity jobs run" "false none false false" "scripts/check-cli-parity.sh" "scripts/write-release-notes_test.sh"
check "another workflow" "false none false false" ".github/workflows/release.yml"
check "settings.json, which SkillDirectoryTests read" "true none false false" "settings.json"
check "the ticket standard, which a skill suite reads" "false none false true" "docs/ticket-standard.md"
check "a version bump, which comes before a release" "true full false false" "VERSION"
check "the CLI reference, which a test reads" "true none false false" "docs/cli.md"

echo "several areas add up"
check "full beats arm64, in either order" "true full false false" "Packages/CrowCore/Sources/A.swift" "Package.swift"
check "full beats arm64, in either order (2)" "true full false false" "Package.swift" "Packages/CrowCore/Sources/A.swift"
check "docs don't cancel Swift" "true arm64 false false" "Packages/CrowCore/Sources/A.swift" "docs/a.md"

echo "diff mode"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/crow-ci-changes-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
(
  cd "$TMP"
  git init -q .
  git config user.email ci@crow.test
  git config user.name "Crow CI"
  git config commit.gpgsign false
  echo a > README.md && git add . && git commit -qm base
  mkdir docs && echo b > docs/a.md && git add . && git commit -qm docs
  mkdir -p Packages/A && echo 'let a = 1' > Packages/A/A.swift && git add . && git commit -qm swift
  printf '#if arch(arm64)\nlet b = 1\n#else\nlet b = 2\n#endif\n' > Packages/A/B.swift
  git add . && git commit -qm arch
  git tag arch
  echo 'let b = 1' > Packages/A/B.swift && git add . && git commit -qm unguard
  git tag unguard
  git checkout -q arch && git rm -q Packages/A/B.swift && git commit -qm delete
  git tag delete
)
universal() { (cd "$TMP" && bash "$SRC" "$1" "$2" | sed -n 's/^universal=//p'); }
diffed="$(cd "$TMP" && bash "$SRC" arch~3 arch~2 | head -1)"
broken="$(cd "$TMP" && bash "$SRC" nosuchref HEAD 2>/dev/null | head -1)"
for pair in "a docs-only commit:swift=false:$diffed" \
  "a diff that fails runs everything:swift=true:$broken" \
  "Swift without #if arch builds arm64:arm64:$(universal arch~2 arch~1)" \
  "a file with #if arch builds both slices:full:$(universal arch~1 arch)" \
  "removing the #if arch builds both slices:full:$(universal arch unguard)" \
  "deleting its file builds both slices:full:$(universal arch delete)"; do
  IFS=: read -r name expected actual <<<"$pair"
  if [ "$expected" = "$actual" ]; then
    pass=$((pass + 1)); echo "  ok: $name"
  else
    fail=$((fail + 1)); echo "  FAIL: $name (expected $expected, got $actual)"
  fi
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
