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
# Two runs in one worktree take turns: SwiftPM locks the build folder, and this
# script holds a lock of its own through a coverage run. Runs in different
# worktrees don't affect each other.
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
ARGS=("$@")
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

# --disable-build-manifest-caching makes SwiftPM plan every run afresh. It keeps
# its plan in the build folder, and its native build system (the default before
# Swift 6.4) would otherwise reuse the last package's plan for this one: compile
# nothing, run the other package's tests and exit 0. swift-pkg_real_test.sh
# covers that.
COMMON=(
  --package-path "$ROOT/Packages/$PKG"
  --scratch-path "$ROOT/.build/packages"
  --disable-build-manifest-caching
)

COVERAGE=0
for arg in "$@"; do
  if [ "$arg" = "--enable-code-coverage" ]; then COVERAGE=1; fi
done

if [ "$ACTION" = build ] || [ "$COVERAGE" -eq 0 ]; then
  exec "$SWIFT_BIN" "$ACTION" "${COMMON[@]}" "$@"
fi

# One coverage run at a time per worktree, from the test run to the copied
# export. SwiftPM's lock covers a single `swift` command, so a waiting coverage
# run would otherwise start between the two and clear the codecov folder. The
# script runs itself again under the lock, which the kernel drops when that run
# ends, however it ends. flock is the Linux tool, lockf the macOS one. flock needs
# -o, or a process a test leaves behind would inherit the lock and keep it.
if [ -z "${CROW_SWIFT_PKG_LOCKED:-}" ]; then
  LOCK="$ROOT/.build/packages-coverage.lock"
  mkdir -p "$ROOT/.build"
  if command -v flock >/dev/null 2>&1; then
    TRY=(flock -n "$LOCK") WAIT=(flock -o "$LOCK")
  elif command -v lockf >/dev/null 2>&1; then
    TRY=(lockf -k -s -t 0 "$LOCK") WAIT=(lockf -k "$LOCK")
  else
    echo "ERROR: a coverage run needs flock or lockf" >&2
    exit 1
  fi
  "${TRY[@]}" true || echo "Another coverage run is using this worktree; waiting for it to finish..." >&2
  CROW_SWIFT_PKG_LOCKED=1 exec "${WAIT[@]}" bash "${BASH_SOURCE[0]}" "${ARGS[@]}"
fi
unset CROW_SWIFT_PKG_LOCKED

STAGED="$ROOT/Packages/$PKG/.build/shared/debug/codecov"
# An export from an earlier run must never stand in for this one: not the staged
# copy, and not the one still in the build folder. SwiftPM clears that one only
# once the build succeeds, so after a failed compile it is still there. The
# marker's time tells the two apart (`find -newer`, because bash 3.2's `-nt`
# compares whole seconds).
rm -f "$STAGED/$PKG.json"
marker="$(mktemp "${TMPDIR:-/tmp}/crow-swift-pkg.XXXXXX")"
trap 'rm -f "$marker"' EXIT
rc=0
"$SWIFT_BIN" test "${COMMON[@]}" "$@" || rc=$?
# A suite that ran and failed can still have written an export. The lookup gets
# the caller's arguments too: `-c release` or `--build-system` moves the folder.
export_path="$("$SWIFT_BIN" test "${COMMON[@]}" "$@" --show-codecov-path 2>/dev/null | tail -1)" || export_path=""
if [ -n "$export_path" ] && [ -f "$export_path" ] && [ -n "$(find "$export_path" -newer "$marker")" ]; then
  mkdir -p "$STAGED"
  cp "$export_path" "$STAGED/$PKG.json"
elif [ "$rc" -eq 0 ]; then
  echo "ERROR: $PKG passed but wrote no new coverage export (looked at: ${export_path:-nowhere})" >&2
  rc=1
fi
exit "$rc"
