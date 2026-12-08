#!/usr/bin/env bash
# Unit tests for scripts/build-agent-runtime.sh (crow#1615). No npm install and
# no esbuild: the licence and Mach-O helpers run against fixtures. Needs node
# (the helpers parse esbuild's metafile with it) and python3 (is_macho).
#
# shellcheck disable=SC1091
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=build-agent-runtime.sh
source "$SCRIPT_DIR/build-agent-runtime.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-build-agent-runtime-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# A source tree whose metafile names a scoped package, a plain one, a package
# nested in another's node_modules, and the sidecar's own files.
SRC="$TMP/src"
mkdir -p "$SRC/node_modules/@scope/pkg" "$SRC/node_modules/plain/lib" \
  "$SRC/node_modules/plain/node_modules/inner"
printf 'scope licence\n' > "$SRC/node_modules/@scope/pkg/LICENSE.md"
printf 'plain licence\n' > "$SRC/node_modules/plain/license"
printf 'inner licence\n' > "$SRC/node_modules/plain/node_modules/inner/COPYING.txt"
cat > "$TMP/meta.json" <<'EOF'
{"inputs": {
  "sidecar.mjs": {}, "bridge.mjs": {},
  "node_modules/@scope/pkg/sdk.mjs": {},
  "node_modules/@scope/pkg/core.mjs": {},
  "node_modules/plain/lib/index.js": {},
  "node_modules/plain/node_modules/inner/index.js": {}
}}
EOF

echo "agent_runtime_bundled_packages"
check "one line per package dir, sorted" \
  "node_modules/@scope/pkg node_modules/plain node_modules/plain/node_modules/inner" \
  "$(agent_runtime_bundled_packages "$TMP/meta.json" | tr '\n' ' ' | sed 's/ $//')"

echo "agent_runtime_copy_licenses"
OUT="$TMP/out"
check_rc "every package has a licence" 0 agent_runtime_copy_licenses "$TMP/meta.json" "$SRC" "$OUT"
check "scoped package keeps its scope folder" "scope licence" \
  "$(cat "$OUT/THIRD_PARTY_LICENSES/@scope/pkg.md")"
check "lower-case licence name" "plain licence" "$(cat "$OUT/THIRD_PARTY_LICENSES/plain.md")"
check "nested package, COPYING" "inner licence" "$(cat "$OUT/THIRD_PARTY_LICENSES/inner.md")"

rm "$SRC/node_modules/plain/license"
check_rc "a bundled package without a licence fails" 1 \
  agent_runtime_copy_licenses "$TMP/meta.json" "$SRC" "$TMP/out-missing"
missing_message() {
  { agent_runtime_copy_licenses "$TMP/meta.json" "$SRC" "$TMP/out-msg" >/dev/null; } 2>&1 || true
}
check "the failure names the package" "ERROR: no licence file in bundled package(s): plain" \
  "$(missing_message)"

echo "agent_runtime_require_no_macho"
mkdir -p "$TMP/clean/THIRD_PARTY_LICENSES"
printf '#!/usr/bin/env node\n' > "$TMP/clean/agent-runtime.mjs"
printf '{}\n' > "$TMP/clean/versions.json"
check_rc "plain JavaScript passes" 0 agent_runtime_require_no_macho "$TMP/clean"
printf '\xcf\xfa\xed\xfe' > "$TMP/clean/THIRD_PARTY_LICENSES/claude"
check_rc "a Mach-O anywhere in the output fails" 1 agent_runtime_require_no_macho "$TMP/clean"

echo "agent_runtime_node_min"
mkdir -p "$TMP/pkg"
printf '{"engines":{"node":">=18.14.0"}}\n' > "$TMP/pkg/package.json"
check "reads engines.node" "18.14.0" "$(agent_runtime_node_min "$TMP/pkg")"
printf '{"engines":{"node":"^18"}}\n' > "$TMP/pkg/package.json"
check_rc "a range it can't state as a floor fails" 1 agent_runtime_node_min "$TMP/pkg"

echo "agent_runtime_protocol"
printf 'export const PROTOCOL_VERSION = 7;\n' > "$TMP/pkg/bridge.mjs"
check "reads PROTOCOL_VERSION from bridge.mjs" "7" "$(agent_runtime_protocol "$TMP/pkg")"
check "the real bridge.mjs" "1" "$(agent_runtime_protocol "$SCRIPT_DIR/../Packages/CrowDaemon/agent-runtime")"

echo "agent_runtime_install_output"
STAGE="$TMP/stage"
mkdir -p "$STAGE/THIRD_PARTY_LICENSES" "$TMP/dest/THIRD_PARTY_LICENSES"
printf 'new\n' > "$STAGE/agent-runtime.mjs"
printf '{}\n' > "$STAGE/versions.json"
printf 'kept\n' > "$TMP/dest/README.md"
printf 'stale\n' > "$TMP/dest/THIRD_PARTY_LICENSES/gone.md"
agent_runtime_install_output "$STAGE" "$TMP/dest"
check "the bundle is replaced" "new" "$(cat "$TMP/dest/agent-runtime.mjs")"
check "the committed README stays" "kept" "$(cat "$TMP/dest/README.md")"
check "a stale licence is removed" "0" "$( [ -e "$TMP/dest/THIRD_PARTY_LICENSES/gone.md" ] && echo 1 || echo 0 )"

echo "build_agent_runtime_main without npm"
no_npm_soft() { PATH="$TMP/empty-path" build_agent_runtime_main; }
no_npm_hard() { PATH="$TMP/empty-path" build_agent_runtime_main --require; }
mkdir -p "$TMP/empty-path"
check_rc "warns and succeeds" 0 no_npm_soft
check "one warning line" "1" "$(no_npm_soft 2>&1 | grep -c WARNING)"
check_rc "--require fails" 1 no_npm_hard
check_rc "unknown argument" 2 build_agent_runtime_main --bogus

echo
if [ "$fail" -ne 0 ]; then
  echo "FAILED: $fail  passed: $pass"
  exit 1
fi
echo "PASSED: $pass"
