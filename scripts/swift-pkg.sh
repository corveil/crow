#!/usr/bin/env bash
# Build or test one package under Packages/, sharing one build folder with every
# other package in this worktree.
#
#   bash scripts/swift-pkg.sh test  CrowEngine [swift test args...]
#   bash scripts/swift-pkg.sh build CrowDaemon [swift build args...]
#
# Plain `swift test --package-path Packages/<Pkg>` gives each package its own
# Packages/<Pkg>/.build, so CrowCore and the rest of the tree are compiled again
# for every package you touch. Here they compile once, into .build/packages.
#
# The root package (`make daemon`, `swift build`) keeps its own .build on
# purpose. Its products build the same modules with other settings, so in one
# folder the root and the packages keep recompiling each other's output.
#
# Two runs in one worktree take turns: SwiftPM locks the build folder. Runs in
# different worktrees don't affect each other.
#
# With --enable-code-coverage, `swift test` clears the build folder's codecov
# directory when it starts, which would drop the previous package's export. So
# each export is copied to where scripts/coverage-summary.sh looks for it:
# Packages/<Pkg>/.build/shared/debug/codecov/<Pkg>.json.
#
# Env override (tests): SWIFT_BIN.
#
# bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFT_BIN="${SWIFT_BIN:-swift}"

usage() {
  echo "usage: swift-pkg.sh build|test <Package> [swift args...]" >&2
  exit 2
}

[ $# -ge 2 ] || usage
ACTION=$1
PKG=$2
shift 2
case "$ACTION" in
  build|test) ;;
  *) usage ;;
esac
# Accept Packages/CrowCore and Packages/CrowCore/ too.
PKG="${PKG%/}"
PKG="${PKG##*/}"
if [ ! -f "$ROOT/Packages/$PKG/Package.swift" ]; then
  echo "ERROR: no package at Packages/$PKG" >&2
  exit 2
fi

COMMON=(--package-path "$ROOT/Packages/$PKG" --scratch-path "$ROOT/.build/packages")

COVERAGE=0
for arg in "$@"; do
  if [ "$arg" = "--enable-code-coverage" ]; then COVERAGE=1; fi
done

if [ "$ACTION" = build ] || [ "$COVERAGE" -eq 0 ]; then
  exec "$SWIFT_BIN" "$ACTION" "${COMMON[@]}" "$@"
fi

STAGED="$ROOT/Packages/$PKG/.build/shared/debug/codecov"
# A leftover export from an earlier run must never stand in for this one.
rm -f "$STAGED/$PKG.json"
rc=0
"$SWIFT_BIN" test "${COMMON[@]}" "$@" || rc=$?
# A red suite can still have written an export; one that never ran hasn't.
export_path="$("$SWIFT_BIN" test "${COMMON[@]}" --show-codecov-path 2>/dev/null | tail -1)" || export_path=""
if [ -n "$export_path" ] && [ -f "$export_path" ]; then
  mkdir -p "$STAGED"
  cp "$export_path" "$STAGED/$PKG.json"
elif [ "$rc" -eq 0 ]; then
  echo "ERROR: $PKG passed but wrote no coverage export (looked at: ${export_path:-nowhere})" >&2
  rc=1
fi
exit "$rc"
