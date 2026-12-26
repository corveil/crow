#!/usr/bin/env bash
# Unit tests for scripts/package-release.sh. No Swift build — the helpers are
# exercised with fixtures and a mocked lipo. The real dual-arch compile lives
# in ci.yml's Universal macOS Build job (CROW-1192).
#
# shellcheck disable=SC1091,SC2016,SC2030,SC2031,SC2034,SC2329
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/package-release.sh"

# shellcheck source=package-release.sh
source "$SRC"

pass=0
fail=0
check() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
    echo "  ok: $1"
  else
    fail=$((fail + 1))
    echo "  FAIL: $1"
    echo "    expected: [$2]"
    echo "    actual:   [$3]"
  fi
}

check_rc() {
  local name=$1 expected=$2
  shift 2
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  check "$name" "$expected" "$rc"
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-package-release-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

echo "paths"
check "arm64 products dir" ".build/arm64-apple-macosx/release" "$(arch_products_dir arm64)"
check "x86_64 products dir" ".build/x86_64-apple-macosx/release" "$(arch_products_dir x86_64)"
check "thin crow path" ".build/arm64-apple-macosx/release/crow" "$(thin_product_path arm64 crow)"
check "universal products dir" ".build/universal/release" "$UNIVERSAL_PRODUCTS_DIR"

echo "CROW-1192: never two --arch on one swift build"
# Pin the invocation shape, not just the helpers: a future "simplification"
# back to two --arch flags on one swift build is exactly the XCBuild path
# that broke the v0.2.0 cut.
if grep -qE -- '--arch[[:space:]]+arm64[[:space:]]+--arch[[:space:]]+x86_64' "$SRC"; then
  check "script has no dual --arch invocation" "absent" "present"
else
  check "script has no dual --arch invocation" "absent" "absent"
fi
check_rc "rejects unknown arch" 1 swift_build_release_arch ppc

echo "package_release_main"
unset CROW_VERSION || true
check_rc "missing CROW_VERSION" 1 package_release_main
# Check the message, not just the exit code: off Darwin a release build fails
# anyway. The stubs keep a broken guard from starting a real build here, and
# show that ci-smoke gets past it.
release_attempt() { # ARCHS VERSION
  (
    bash() { :; }
    build_universal_products() { echo "building: $RELEASE_ARCHS"; exit 0; }
    RELEASE_ARCHS=$1
    CROW_VERSION=$2
    package_release_main 2>&1
  ) || true
}
refusal="ERROR: CROW_RELEASE_ARCHS='arm64' is only for the ci-smoke build; a release needs both slices"
check "a release refuses a single slice" "$refusal" "$(release_attempt arm64 1.2.3)"
check "so does a dev build" "$refusal" "$(release_attempt arm64 0.2.0-dev.abc1234)"
check "a release builds both slices" "building: arm64 x86_64" "$(release_attempt "arm64 x86_64" 1.2.3)"
check "ci-smoke may build one" "building: arm64" "$(release_attempt arm64 ci-smoke)"
check "both slices are the default" "arm64 x86_64" \
  "$(env -u CROW_RELEASE_ARCHS bash -c 'source "$1"; echo "$RELEASE_ARCHS"' _ "$SRC")"

echo "lipo helpers"
# A fake lipo so this suite runs on the Ubuntu shellcheck job (no Darwin toolchain).
# Named `fake-lipo`, not `lipo`: macOS Parental Controls refuses an unsigned
# script run under a real tool's name (CROW-1641).
cat > "$TMP/fake-lipo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-archs" ]; then
  echo "arm64 x86_64"
  exit 0
fi
if [ "${1:-}" = "-create" ]; then
  # lipo -create -output dest a b
  dest=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -create) shift ;;
      -output) dest=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'fat\n' > "$dest"
  exit 0
fi
echo "unexpected lipo argv: $*" >&2
exit 2
EOF
chmod +x "$TMP/fake-lipo"
LIPO_BIN="$TMP/fake-lipo"

mkdir -p "$TMP/work/.build/arm64-apple-macosx/release" \
  "$TMP/work/.build/x86_64-apple-macosx/release"
printf 'arm\n' > "$TMP/work/.build/arm64-apple-macosx/release/crow"
printf 'x86\n' > "$TMP/work/.build/x86_64-apple-macosx/release/crow"
(
  cd "$TMP/work"
  lipo_create_universal crow "$TMP/work/crow.fat"
)
check "lipo wrote dest" "fat" "$(cat "$TMP/work/crow.fat")"
check_rc "require_universal_archs on fat" 0 require_universal_archs "$TMP/work/crow.fat"

# Thin-only fake: missing x86_64 should fail the arch gate.
cat > "$TMP/lipo-thin" <<'EOF'
#!/usr/bin/env bash
echo "arm64"
EOF
chmod +x "$TMP/lipo-thin"
LIPO_BIN="$TMP/lipo-thin"
check_rc "require_universal_archs missing x86_64" 1 require_universal_archs "$TMP/work/crow.fat"
arm64_only_archs() { ( RELEASE_ARCHS=arm64; require_universal_archs "$TMP/work/crow.fat" ); }
check_rc "an arm64-only build needs only arm64" 0 arm64_only_archs

echo "copy_release_bundles"
LIPO_BIN="$TMP/fake-lipo"
mkdir -p "$TMP/work/.build/arm64-apple-macosx/release/CrowDaemon_CrowDaemon.bundle"
printf 'ui\n' > "$TMP/work/.build/arm64-apple-macosx/release/CrowDaemon_CrowDaemon.bundle/index.html"
mkdir -p "$TMP/work/dest"
(
  cd "$TMP/work"
  copy_release_bundles "$TMP/work/dest"
)
check "copied daemon bundle" "ui" "$(cat "$TMP/work/dest/CrowDaemon_CrowDaemon.bundle/index.html")"

mkdir -p "$TMP/empty-src/.build/arm64-apple-macosx/release" "$TMP/empty-dest"
missing_bundles() {
  ( cd "$TMP/empty-src" && copy_release_bundles "$TMP/empty-dest" )
}
check_rc "copy_release_bundles missing bundles" 1 missing_bundles

echo "require_agent_runtime_files (crow#1615)"
STAGED="$TMP/staged"
RUNTIME="$STAGED/CrowDaemon_CrowDaemon.bundle/Contents/Resources/agent-runtime"
mkdir -p "$RUNTIME"
printf '#!/usr/bin/env node\n' > "$RUNTIME/agent-runtime.mjs"
printf '{"protocol":1}\n' > "$RUNTIME/versions.json"
check_rc "staged bundle with the runtime" 0 require_agent_runtime_files "$STAGED"
rm "$RUNTIME/versions.json"
check_rc "staged bundle missing versions.json" 1 require_agent_runtime_files "$STAGED"
printf '{"protocol":1}\n' > "$RUNTIME/versions.json"
rm "$RUNTIME/agent-runtime.mjs"
check_rc "staged bundle missing agent-runtime.mjs" 1 require_agent_runtime_files "$STAGED"
printf '\xcf\xfa\xed\xfe' > "$RUNTIME/agent-runtime.mjs"
check_rc "a Mach-O agent-runtime.mjs fails" 1 require_agent_runtime_files "$STAGED"
mkdir -p "$TMP/no-runtime/CrowDaemon_CrowDaemon.bundle/Contents/Resources/web"
check_rc "staged bundle with no agent-runtime/" 1 require_agent_runtime_files "$TMP/no-runtime"
check_rc "no CrowDaemon bundle at all" 1 require_agent_runtime_files "$TMP/empty-dest"
FLAT="$TMP/flat/CrowDaemon_CrowDaemon.bundle/agent-runtime"
mkdir -p "$FLAT"
printf 'x\n' > "$FLAT/agent-runtime.mjs"
printf '{}\n' > "$FLAT/versions.json"
check_rc "a flat (non-macOS) bundle layout" 0 require_agent_runtime_files "$TMP/flat"

echo "package_release_main builds the runtime with --require before Swift"
# Order matters: the Swift build copies Resources/agent-runtime into the bundle.
runtime_line="$(grep -n 'build-agent-runtime.sh --require' "$SRC" | head -1 | cut -d: -f1)"
swift_line="$(grep -n '^  build_universal_products$' "$SRC" | head -1 | cut -d: -f1)"
check "--require runs before build_universal_products" "yes" \
  "$( [ -n "$runtime_line" ] && [ -n "$swift_line" ] && [ "$runtime_line" -lt "$swift_line" ] && echo yes || echo no )"

echo "lipo_create_universal missing thin product"
printf 'arm-crowd\n' > "$TMP/work/.build/arm64-apple-macosx/release/crowd"
rm -f "$TMP/work/.build/x86_64-apple-macosx/release/crowd"
missing_x86_crowd() {
  ( cd "$TMP/work" && lipo_create_universal crowd "$TMP/work/crowd.fat" )
}
check_rc "missing x86_64 crowd" 1 missing_x86_crowd
arm64_only_crowd() {
  ( cd "$TMP/work" && RELEASE_ARCHS=arm64 && lipo_create_universal crowd "$TMP/work/crowd.arm" )
}
check_rc "an arm64-only build doesn't need it" 0 arm64_only_crowd

echo "EXIT trap STAGING_ROOT is not local"
# The Universal macOS Build job compiled, lipo'd, smoked, and packed, then
# died here: package_release_main returned, EXIT fired, STAGING_ROOT was gone.
if grep -qE 'local[[:space:]]+STAGING_ROOT' "$SRC"; then
  check "STAGING_ROOT is not local" "absent" "present"
else
  check "STAGING_ROOT is not local" "absent" "absent"
fi

STAGING_ROOT="$TMP/clean-me"
mkdir -p "$STAGING_ROOT/x"
( trap cleanup_staging EXIT; exit 0 )
check "success EXIT removes staging" "0" "$( [ -d "$STAGING_ROOT" ] && echo 1 || echo 0 )"

STAGING_ROOT="$TMP/keep-me"
mkdir -p "$STAGING_ROOT/x"
( trap cleanup_staging EXIT; exit 1 ) || true
check "failure EXIT keeps staging" "1" "$( [ -d "$STAGING_ROOT" ] && echo 1 || echo 0 )"

echo
if [ "$fail" -ne 0 ]; then
  echo "FAILED: $fail  passed: $pass"
  exit 1
fi
echo "PASSED: $pass"
