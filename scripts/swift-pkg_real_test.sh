#!/usr/bin/env bash
# scripts/swift-pkg.sh against real SwiftPM, on three tiny packages in a temp
# folder: whatever ran before, `swift-pkg.sh build|test <Pkg>` must build and
# test <Pkg>.
#
# SwiftPM keeps its build plan in the build folder, which these packages share.
# After a few runs of one package it takes that plan as current, and the next
# package's run then reuses it: it compiles nothing, runs the first package's
# tests and exits 0. swift-pkg_test.sh, with its fake `swift`, can't see that.
#
# It also overlaps two coverage runs, which share one codecov folder.
#
# Extra arguments go to every swift-pkg.sh call, e.g. `--build-system native`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/crow-swift-pkg-real.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
EXTRA=("$@")

mkdir -p "$TMP/scripts"
cp "$SCRIPT_DIR/swift-pkg.sh" "$TMP/scripts/"

package() { # NAME [DEPENDENCY]
  local name=$1 dep=${2:-} deps="" uses=""
  if [ -n "$dep" ]; then
    deps=".package(path: \"../$dep\")"
    uses="\"$dep\""
  fi
  mkdir -p "$TMP/Packages/$name/Sources/$name" "$TMP/Packages/$name/Tests/${name}Tests"
  cat > "$TMP/Packages/$name/Package.swift" <<EOF
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "$name",
    products: [.library(name: "$name", targets: ["$name"])],
    dependencies: [$deps],
    targets: [
        .target(name: "$name", dependencies: [$uses]),
        .testTarget(name: "${name}Tests", dependencies: ["$name"]),
    ]
)
EOF
  echo "public func value$name() -> Int { 1 }" > "$TMP/Packages/$name/Sources/$name/$name.swift"
  cat > "$TMP/Packages/$name/Tests/${name}Tests/${name}Tests.swift" <<EOF
import Testing
@testable import $name
@Test func ran$name() { #expect(value$name() == 1) }
EOF
}
package Base
package Alpha Base
package Beta Base

pass=0
fail=0
check() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1)); echo "  ok: $1"
  else
    fail=$((fail + 1)); echo "  FAIL: $1 (expected $2, got $3)"
    tail -5 "$TMP/out" | sed 's/^/      /'
  fi
}
# run ACTION PKG -> "ok" or "failed", then the names of the tests that ran
run() {
  local result=ok
  bash "$TMP/scripts/swift-pkg.sh" "$1" "$2" ${EXTRA[@]+"${EXTRA[@]}"} > "$TMP/out" 2>&1 || result=failed
  echo "$result$(grep -oE 'ran(Base|Alpha|Beta)' "$TMP/out" | sort -u | tr '\n' ' ' | sed 's/^/ /; s/ $//')"
}
edit() { echo "// edit $2" >> "$TMP/Packages/$1/Sources/$1/$1.swift"; }
break_it() { echo 'let broken: Int = "not an Int"' > "$TMP/Packages/$1/Sources/$1/Broken.swift"; }
staged() { # PKG -> the package whose source its staged export measured
  grep -oE 'Sources/(Alpha|Beta)/' "$TMP/Packages/$1/.build/shared/debug/codecov/$1.json" 2>/dev/null | sort -u | cut -d/ -f2 | tr '\n' ' ' | sed 's/ $//'
}
overlap() { # PKG
  local result=ok
  bash "$TMP/scripts/swift-pkg.sh" test "$1" --enable-code-coverage ${EXTRA[@]+"${EXTRA[@]}"} > "$TMP/$1.out" 2>&1 || result=failed
  echo "$result" > "$TMP/$1.result"
}
mend() { rm "$TMP/Packages/$1/Sources/$1/Broken.swift"; }

check "Beta's first run" "ok ranBeta" "$(run test Beta)"
for i in 1 2 3; do
  edit Alpha "$i"
  check "Alpha, run $i" "ok ranAlpha" "$(run test Alpha)"
done
break_it Beta
check "a broken Beta fails after repeated Alpha tests" "failed" "$(run test Beta)"
mend Beta
check "Beta runs its own tests again" "ok ranBeta" "$(run test Beta)"
check "Alpha after Beta" "ok ranAlpha" "$(run test Alpha)"
check "Alpha again, nothing changed" "ok ranAlpha" "$(run test Alpha)"
check "Beta after Alpha, nothing changed" "ok ranBeta" "$(run test Beta)"

for i in 1 2 3; do check "build Alpha, run $i" "ok" "$(run build Alpha)"; done
break_it Beta
check "a broken Beta fails to build after repeated Alpha builds" "failed" "$(run build Beta)"

mend Beta

# Coverage runs of two packages at once: each must keep its own export.
overlap Alpha &
sleep 1
overlap Beta &
wait
for pkg in Alpha Beta; do
  cp "$TMP/$pkg.out" "$TMP/out"
  check "$pkg's coverage run survives an overlapping one" "ok $pkg" "$(cat "$TMP/$pkg.result") $(staged "$pkg")"
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
