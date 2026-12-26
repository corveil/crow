#!/usr/bin/env bash
# Unit tests for scripts/swift-pkg.sh, against a fake `swift` that records its
# arguments. No Swift build runs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/crow-swift-pkg-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# A tree of its own, so nothing here touches the real Packages/ or .build.
mkdir -p "$TMP/scripts" "$TMP/Packages/CrowCore"
cp "$SCRIPT_DIR/swift-pkg.sh" "$TMP/scripts/"
: > "$TMP/Packages/CrowCore/Package.swift"
TREE="$(cd "$TMP" && pwd)"

cat > "$TMP/swift" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
for a in "$@"; do
  if [ "$a" = --show-codecov-path ]; then echo "$FAKE_EXPORT"; exit 0; fi
done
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
COMMON="--package-path $TREE/Packages/CrowCore --scratch-path $TREE/.build/packages"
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

echo new > "$FAKE_EXPORT"
run test CrowCore --enable-code-coverage
check "coverage: the export is staged" "0:new" "$rc:$(cat "$STAGED")"
echo red > "$FAKE_EXPORT"
FAKE_RC=1 run test CrowCore --enable-code-coverage
check "coverage: a red suite keeps its export and its exit code" "1:red" "$rc:$(cat "$STAGED")"
rm "$FAKE_EXPORT"
FAKE_RC=1 run test CrowCore --enable-code-coverage
check "coverage: a stale export doesn't outlive a failed run" "1:gone" "$rc:$([ -f "$STAGED" ] && echo there || echo gone)"
run test CrowCore --enable-code-coverage
check "coverage: a green suite with no export fails" 1 "$rc"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
