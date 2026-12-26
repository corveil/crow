#!/usr/bin/env bash
# Unit tests for scripts/swift-pkg.sh, against a fake `swift` that records its
# arguments. No Swift build runs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/crow-swift-pkg-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# A tree of its own, so nothing here touches the real Packages/ or .build.
mkdir -p "$TMP/scripts" "$TMP/Packages/CrowCore" "$TMP/Packages/CrowGit"
cp "$SCRIPT_DIR/swift-pkg.sh" "$TMP/scripts/"
: > "$TMP/Packages/CrowCore/Package.swift"
: > "$TMP/Packages/CrowGit/Package.swift"
TREE="$(cd "$TMP" && pwd)"

cat > "$TMP/swift" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
for a in "$@"; do
  if [ "$a" = --show-codecov-path ]; then sleep "${FAKE_LOOKUP:-0}"; echo "$FAKE_EXPORT"; exit 0; fi
done
if [ -n "${FAKE_LEAK:-}" ]; then sleep 30 >/dev/null 2>&1 & echo $! > "$FAKE_LEAK"; fi
if [ -n "${FAKE_WRITES:-}" ]; then
  sleep 0.1 # later than the script's marker, on any filesystem clock
  echo "$FAKE_WRITES" > "$FAKE_EXPORT"
fi
exit "${FAKE_RC:-0}"
SH
chmod +x "$TMP/swift"
export SWIFT_BIN="$TMP/swift" FAKE_LOG="$TMP/log" FAKE_EXPORT="$TMP/export.json"

pass=0
fail=0
check() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1)); echo "  ok: $1"
  else
    fail=$((fail + 1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"
  fi
}
run() { # run ARGS... -> sets rc and log
  : > "$FAKE_LOG"
  rc=0
  bash "$TREE/scripts/swift-pkg.sh" "$@" >/dev/null 2>&1 || rc=$?
  log="$(head -1 "$FAKE_LOG")"
}
COMMON="--package-path $TREE/Packages/CrowCore --scratch-path $TREE/.build/packages --disable-build-manifest-caching"
STAGED="$TREE/Packages/CrowCore/.build/shared/debug/codecov/CrowCore.json"

run test CrowCore --filter Foo
check "test passes its arguments on" "test $COMMON --filter Foo" "$log"
run build Packages/CrowCore/
check "a path names the package too" "build $COMMON" "$log"
FAKE_RC=3 run test CrowCore
check "a failing suite's exit code comes through" 3 "$rc"
run test NoSuchPackage
check "an unknown package is refused" "2:" "$rc:$log"
run clean CrowCore
check "an unknown action is refused" "2:" "$rc:$log"

# FAKE_WRITES is what the suite leaves as its export. Unset, it writes none, and
# an older export stays in the build folder: what SwiftPM does when the compile
# fails.
FAKE_WRITES=new run test CrowCore --enable-code-coverage
check "coverage: the export is staged" "0:new" "$rc:$(cat "$STAGED")"
FAKE_WRITES=new run test CrowCore --enable-code-coverage -c release
check "coverage: the export is looked up with the run's own arguments" \
  "test $COMMON --enable-code-coverage -c release --show-codecov-path" "$(tail -1 "$FAKE_LOG")"
FAKE_WRITES=red FAKE_RC=1 run test CrowCore --enable-code-coverage
check "coverage: a red suite keeps its export and its exit code" "1:red" "$rc:$(cat "$STAGED")"
staged() { if [ -f "$STAGED" ]; then echo there; else echo gone; fi; }
FAKE_RC=1 run test CrowCore --enable-code-coverage
check "coverage: a failed compile doesn't stage the old export" "1:gone:red" "$rc:$(staged):$(cat "$FAKE_EXPORT")"
run test CrowCore --enable-code-coverage
check "coverage: a green suite with only an old export fails" "1:gone" "$rc:$(staged)"
rm "$FAKE_EXPORT"
run test CrowCore --enable-code-coverage
check "coverage: a green suite with no export fails" "1:gone" "$rc:$(staged)"

# A process the suite leaves running (a tmux server, say) must not keep the lock.
FAKE_LEAK="$TMP/leaked" FAKE_WRITES=a run test CrowCore --enable-code-coverage
SECONDS=0
FAKE_WRITES=b run test CrowCore --enable-code-coverage
check "coverage: a leaked process doesn't hold the lock" "0:b:quick" \
  "$rc:$(cat "$STAGED"):$([ "$SECONDS" -lt 15 ] && echo quick || echo waited)"
kill "$(cat "$TMP/leaked")" 2>/dev/null || true

# Two at once. The slow lookup keeps the gap between a test run and its copy open
# long enough for the other run to replace the export.
overlap() { # PACKAGE
  local rc=0
  FAKE_WRITES="$1" FAKE_LOOKUP=0.5 bash "$TREE/scripts/swift-pkg.sh" test "$1" --enable-code-coverage \
    >/dev/null 2>&1 || rc=$?
  echo "$rc" > "$TMP/$1.rc"
}
overlap CrowCore &
sleep 0.2
overlap CrowGit &
wait
for pkg in CrowCore CrowGit; do
  check "coverage: $pkg keeps its own export when two runs overlap" "0:$pkg" \
    "$(cat "$TMP/$pkg.rc"):$(cat "$TREE/Packages/$pkg/.build/shared/debug/codecov/$pkg.json" 2>/dev/null)"
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
