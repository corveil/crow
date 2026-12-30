#!/usr/bin/env bash
# Unit tests for scripts/build-agent-runtime.sh (crow#1615). No npm install and
# no esbuild: the licence, Mach-O and smoke-run helpers run against fixtures.
# Needs node (the helpers parse esbuild's metafile and run the bundle with it)
# and python3 (is_macho).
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

echo "agent_runtime_runner_protocol"
printf 'export const RUNNER_PROTOCOL_VERSION = 3;\n' > "$TMP/pkg/runner-core.mjs"
check "reads RUNNER_PROTOCOL_VERSION from runner-core.mjs" "3" "$(agent_runtime_runner_protocol "$TMP/pkg")"

echo "agent_runtime_codex_min / agent_runtime_opencode_min"
printf "export const CODEX_VERSION_FLOOR = '9.8.7';\n" > "$TMP/pkg/codex-app-server.mjs"
printf "export const OPENCODE_VERSION_FLOOR = '2.3.4';\n" > "$TMP/pkg/opencode-server.mjs"
check "reads CODEX_VERSION_FLOOR from codex-app-server.mjs" "9.8.7" "$(agent_runtime_codex_min "$TMP/pkg")"
check "reads OPENCODE_VERSION_FLOOR from opencode-server.mjs" "2.3.4" "$(agent_runtime_opencode_min "$TMP/pkg")"
printf "export const OPENCODE_VERSION_FLOOR = '2.3';\n" > "$TMP/pkg/opencode-server.mjs"
check_rc "a floor that isn't X.Y.Z fails" 1 agent_runtime_opencode_min "$TMP/pkg"
check "the real opencode-server.mjs" "2.6.7" \
  "$(agent_runtime_opencode_min "$SCRIPT_DIR/../Packages/CrowDaemon/agent-runtime")"
printf "export const GROK_VERSION_FLOORS = ['1.2.3', '2.3.4'];\n" > "$TMP/pkg/grok-versions.mjs"
check "reads GROK_VERSION_FLOORS from grok-versions.mjs" '["1.2.3","2.3.4"]' "$(agent_runtime_grok_min "$TMP/pkg")"
printf "export const GROK_VERSION_FLOORS = ['1.2'];\n" > "$TMP/pkg/grok-versions.mjs"
check_rc "a Grok Build floor that isn't X.Y.Z fails" 1 agent_runtime_grok_min "$TMP/pkg"
check "the real grok-versions.mjs" '["1.0.122","2.0.31"]' \
  "$(agent_runtime_grok_min "$SCRIPT_DIR/../Packages/CrowDaemon/agent-runtime")"
printf "export const ANTIGRAVITY_VERSION_FLOOR = '1.2.3';\n" > "$TMP/pkg/antigravity-versions.mjs"
check "reads ANTIGRAVITY_VERSION_FLOOR from antigravity-versions.mjs" "1.2.3" "$(agent_runtime_antigravity_min "$TMP/pkg")"
printf "export const ANTIGRAVITY_VERSION_FLOOR = '1.2';\n" > "$TMP/pkg/antigravity-versions.mjs"
check_rc "an Antigravity floor that isn't X.Y.Z fails" 1 agent_runtime_antigravity_min "$TMP/pkg"
check "the real antigravity-versions.mjs" "1.6.1" \
  "$(agent_runtime_antigravity_min "$SCRIPT_DIR/../Packages/CrowDaemon/agent-runtime")"

echo "agent_runtime_smoke"
# Fixture bundles: each prints what a built agent-runtime.mjs might.
bundle() {
  mkdir -p "$TMP/smoke/$1"
  printf '%s\n' "$2" > "$TMP/smoke/$1/agent-runtime.mjs"
  echo "$TMP/smoke/$1"
}
HELLO='console.log(JSON.stringify({type: "hello", protocol: 1, sdk_version: "0.3.357", node_version: process.version}));'
GOOD="$(bundle good "$HELLO")"
check_rc "a bundle that says hello and exits 0 passes" 0 agent_runtime_smoke "$GOOD" 1 0.3.357 18.14.0
check "it says so" "agent-runtime: agent-runtime.mjs starts" \
  "$(agent_runtime_smoke "$GOOD" 1 0.3.357 18.14.0 2>/dev/null | cut -c1-39)"
# What esbuild's ESM output does when a bundled package requires a non-built-in.
DIES="$(bundle dies 'throw new Error("Dynamic require of \"fsevents\" is not supported");')"
check_rc "a bundle that throws while loading fails" 1 agent_runtime_smoke "$DIES" 1 0.3.357 18.14.0
smoke_message() { { agent_runtime_smoke "$1" 1 0.3.357 18.14.0 >/dev/null; } 2>&1 || true; }
check "the failure says it died before hello" \
  "ERROR: the built agent-runtime.mjs exited (status 1) before it said hello" \
  "$(smoke_message "$DIES" | head -1)"
check "and quotes its stderr" "1" "$(smoke_message "$DIES" | grep -c 'Dynamic require of "fsevents"')"
check_rc "another protocol fails" 1 agent_runtime_smoke "$GOOD" 2 0.3.357 18.14.0
check_rc "another SDK version fails" 1 agent_runtime_smoke "$GOOD" 1 0.3.400 18.14.0
NOT_HELLO="$(bundle not-hello 'console.log(JSON.stringify({kind: "ready"}));')"
check_rc "a first line that isn't hello fails" 1 agent_runtime_smoke "$NOT_HELLO" 1 0.3.357 18.14.0
CRASHES="$(bundle crashes "$HELLO process.exit(4);")"
check_rc "hello, then a non-zero exit, fails" 1 agent_runtime_smoke "$CRASHES" 1 0.3.357 18.14.0
ARGS="$(bundle args 'const a = process.argv.slice(2); if (a[0] !== "--cwd" || a[2] !== "--claude" || a[4] !== "--session-id") process.exit(9);
'"$HELLO")"
check_rc "it is started as a stdio session: --cwd, --claude and --session-id" 0 agent_runtime_smoke "$ARGS" 1 0.3.357 18.14.0
check_rc "a node older than node_min can't run it: 3" 3 agent_runtime_smoke "$GOOD" 1 0.3.357 999.0.0
# The runner bundle is run with --check, never with a session.
mkdir -p "$TMP/smoke/runner"
printf '%s\n' 'if (process.argv[2] !== "--check") process.exit(9);
'"$HELLO" > "$TMP/smoke/runner/agent-runner.mjs"
check_rc "agent-runner.mjs is started with --check" 0 agent_runtime_smoke "$TMP/smoke/runner" 1 0.3.357 18.14.0 agent-runner.mjs
check "and named in what it says" "agent-runtime: agent-runner.mjs starts" \
  "$(agent_runtime_smoke "$TMP/smoke/runner" 1 0.3.357 18.14.0 agent-runner.mjs 2>/dev/null | cut -c1-38)"
check_rc "a runner bundle that isn't there fails" 1 agent_runtime_smoke "$GOOD" 1 0.3.357 18.14.0 agent-runner.mjs
# shellcheck disable=SC2016 # the script is single-quoted for the child bash.
check_rc "the real bundle, when built" 0 bash -c '
  dir="$1/../Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime"
  [ -f "$dir/versions.json" ] || exit 0
  v() { node -e "process.stdout.write(String(require(process.argv[1])[process.argv[2]]))" "$dir/versions.json" "$1"; }
  source "$1/build-agent-runtime.sh"
  agent_runtime_smoke "$dir" "$(v protocol)" "$(v sdk_version)" "$(v node_min)" || exit 1
  [ -f "$dir/agent-runner.mjs" ] || exit 0
  agent_runtime_smoke "$dir" "$(v protocol)" "$(v sdk_version)" "$(v node_min)" agent-runner.mjs
' bash "$SCRIPT_DIR"

echo "agent_runtime_runner_harnesses"
mkdir -p "$TMP/harnesses/two" "$TMP/harnesses/none" "$TMP/harnesses/fails" "$TMP/harnesses/bad"
printf '%s\n' 'if (process.argv[2] !== "--check") process.exit(9);
console.log(JSON.stringify({type: "hello", harnesses: ["claude", "codex"]}));' > "$TMP/harnesses/two/agent-runner.mjs"
printf '%s\n' 'console.log(JSON.stringify({type: "hello"}));' > "$TMP/harnesses/none/agent-runner.mjs"
printf '%s\n' 'process.exit(3);' > "$TMP/harnesses/fails/agent-runner.mjs"
printf '%s\n' 'console.log(JSON.stringify({type: "hello", harnesses: ["claude", "../codex"]}));' > "$TMP/harnesses/bad/agent-runner.mjs"
check "the list --check gives, as JSON" '["claude","codex"]' "$(agent_runtime_runner_harnesses "$TMP/harnesses/two")"
check "a runner that names none: nothing" "" "$(agent_runtime_runner_harnesses "$TMP/harnesses/none")"
check "a runner that fails: nothing" "" "$(agent_runtime_runner_harnesses "$TMP/harnesses/fails")"
check "a name that isn't a harness name: nothing" "" "$(agent_runtime_runner_harnesses "$TMP/harnesses/bad")"
check "no runner: nothing" "" "$(agent_runtime_runner_harnesses "$TMP/harnesses/missing")"

echo "agent_runtime_install_output"
STAGE="$TMP/stage"
mkdir -p "$STAGE/THIRD_PARTY_LICENSES" "$TMP/dest/THIRD_PARTY_LICENSES"
printf 'new\n' > "$STAGE/agent-runtime.mjs"
printf 'runner\n' > "$STAGE/agent-runner.mjs"
printf '{}\n' > "$STAGE/versions.json"
printf 'kept\n' > "$TMP/dest/README.md"
printf 'stale\n' > "$TMP/dest/THIRD_PARTY_LICENSES/gone.md"
agent_runtime_install_output "$STAGE" "$TMP/dest"
check "the bundle is replaced" "new" "$(cat "$TMP/dest/agent-runtime.mjs")"
check "the runner bundle is installed" "runner" "$(cat "$TMP/dest/agent-runner.mjs")"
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

echo "build_agent_runtime_main when npm ci fails (offline)"
mkdir -p "$TMP/offline-bin" "$TMP/offline-src"
printf '#!/bin/sh\necho "npm ERR! network request failed" >&2\nexit 1\n' > "$TMP/offline-bin/npm"
chmod +x "$TMP/offline-bin/npm"
ln -s "$(command -v node)" "$TMP/offline-bin/node"
printf '{}\n' > "$TMP/offline-src/package-lock.json"
offline_soft() {
  AGENT_RUNTIME_SRC="$TMP/offline-src" AGENT_RUNTIME_OUT="$TMP/offline-out" PATH="$TMP/offline-bin:/usr/bin:/bin" \
    build_agent_runtime_main
}
offline_hard() {
  AGENT_RUNTIME_SRC="$TMP/offline-src" AGENT_RUNTIME_OUT="$TMP/offline-out" PATH="$TMP/offline-bin:/usr/bin:/bin" \
    build_agent_runtime_main --require
}
check_rc "warns and succeeds" 0 offline_soft
check "one warning line" "1" "$(offline_soft 2>&1 | grep -c WARNING)"
check "nothing is written" "0" "$( [ -e "$TMP/offline-out" ] && echo 1 || echo 0 )"
check_rc "--require fails" 1 offline_hard

echo
if [ "$fail" -ne 0 ]; then
  echo "FAILED: $fail  passed: $pass"
  exit 1
fi
echo "PASSED: $pass"
