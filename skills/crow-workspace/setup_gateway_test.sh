#!/usr/bin/env bash
# Unit tests for the AI-gateway helpers in setup.sh (CROW-402).
#
# Sources setup.sh (the bottom `main` is guarded so sourcing is side-effect free)
# and exercises resolve_gateway_env / gateway_launch_prefix / write_settings_local
# against a synthetic config.json, with a fake `op` on PATH so no real 1Password
# lookup happens.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUP_SH="$SCRIPT_DIR/setup.sh"

pass=0; fail=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"
  fi
}
contains() { # contains <description> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] does not contain [$3]"
  fi
}

# Fake `op` that resolves any reference to a fixed marker. It is a shell
# function, not a script named `op` on PATH: macOS Parental Controls refuses
# an unsigned script run under a real tool's name (CROW-1641). setup.sh is
# sourced below, so its `op read` reaches this function.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
op() { # fake `op read <ref>`
  echo "RESOLVED-SECRET-for-$2"
}
export -f op

# Synthetic devRoot + config.json.
DEV_ROOT="$TMP/devroot"
mkdir -p "$DEV_ROOT/.claude"
cat > "$DEV_ROOT/.claude/config.json" <<'JSON'
{
  "workspaces": [
    {
      "id": "00000000-0000-0000-0000-000000000001",
      "name": "Corveil",
      "provider": "github",
      "cli": "gh",
      "gateway": {
        "baseURL": "https://corveil.io",
        "customHeaders": {
          "x-citadel-api-key": "op://Vault/Citadel/api_key",
          "x-plain": "literal-value"
        },
        "machineKey": "op://Vault/Machine/key"
      }
    },
    {
      "id": "00000000-0000-0000-0000-000000000002",
      "name": "Personal",
      "provider": "github",
      "cli": "gh"
    }
  ]
}
JSON

# Source the helpers (main is guarded). NOTE: sourcing setup.sh runs its
# top-level global initializers (DEV_ROOT="", WORKSPACE="", …), so any globals
# the tests rely on must be assigned *after* this line.
# shellcheck disable=SC1090
source "$SETUP_SH"
DEV_ROOT="$TMP/devroot"
# Keep the tool env script out of the live state dir (ADR 0012).
CROW_TOOL_ENV_SCRIPT="$TMP/state/crow-claude-tool-env.sh"

echo "== gateway-present workspace =="
WORKSPACE="Corveil"
WORKTREE_PATH="$DEV_ROOT/Corveil/repo-1-slug"
SESSION_ID="ABCD-1234"
WS_GATEWAY_RESOLVED=false; WS_HAS_GATEWAY=false; WS_BASE_URL=""; WS_CUSTOM_HEADERS=""

resolve_gateway_env
check "WS_HAS_GATEWAY true" "true" "$WS_HAS_GATEWAY"
check "WS_BASE_URL" "https://corveil.io" "$WS_BASE_URL"
contains "op:// header resolved via op read" "$WS_CUSTOM_HEADERS" "x-citadel-api-key: RESOLVED-SECRET-for-op://Vault/Citadel/api_key"
contains "plaintext header passed through" "$WS_CUSTOM_HEADERS" "x-plain: literal-value"

prefix=$(gateway_launch_prefix)
contains "launch prefix sets baseURL" "$prefix" "ANTHROPIC_BASE_URL='https://corveil.io'"
# Two headers → the value has an embedded newline, so it is carried by
# settings.local.json rather than the launch line; the prefix still unsets any
# inherited ANTHROPIC_CUSTOM_HEADERS so the baseURL isn't paired with a stale
# ~/.zshrc header, and must not contain a literal newline.
contains "multi-header prefix unsets inherited headers" "$prefix" "unset ANTHROPIC_CUSTOM_HEADERS && "
check "multi-header prefix omits headers assignment" "0" "$([[ "$prefix" == *"ANTHROPIC_CUSTOM_HEADERS='"* ]] && echo 1 || echo 0)"
check "launch prefix has no embedded newline" "0" "$([[ "$prefix" == *$'\n'* ]] && echo 1 || echo 0)"
contains "multi-header prefix keeps auto-mode server check on (CROW-1426)" "$prefix" "CLAUDE_CODE_AUTO_MODE_SERVER=1 "

mkdir -p "$WORKTREE_PATH"
# Not a git repo → the git-exclude step skips gracefully (rev-parse fails); the
# settings.local.json write still happens, which is what we assert.
write_settings_local
settings="$WORKTREE_PATH/.claude/settings.local.json"
check "settings.local.json written" "yes" "$([[ -f "$settings" ]] && echo yes || echo no)"
contains "env.ANTHROPIC_BASE_URL present" "$(cat "$settings")" '"ANTHROPIC_BASE_URL": "https://corveil.io"'
contains "attribution preserved alongside env" "$(cat "$settings")" '"attribution"'
check "auto-mode server stays off settings.local.json (CROW-1426)" "0" "$(grep -c CLAUDE_CODE_AUTO_MODE_SERVER "$settings")"
# Resolved secret must be present in the file (settings.local.json is the at-rest
# store for re-runs) but the bearer reference scheme must be gone.
contains "resolved secret in env" "$(cat "$settings")" "RESOLVED-SECRET-for-op://Vault/Citadel/api_key"
contains "both headers serialized in env" "$(cat "$settings")" "x-plain: literal-value"
# ADR 0056: the workspace's machine key never reaches an agent.
check "no machine key in settings.local.json" "0" "$(grep -ciE 'machine' "$settings" || true)"
check "no machine key in the resolved headers or launch line" "0" \
  "$([[ "$WS_CUSTOM_HEADERS$prefix" == *[Mm]achine* ]] && echo 1 || echo 0)"
# The file caches a resolved bearer token, so it must be owner-only (0600).
check "settings.local.json is 0600" "600" "$(stat -f '%Lp' "$settings" 2>/dev/null || stat -c '%a' "$settings")"
# CROW-1484: CLAUDE_ENV_FILE names the script that unsets the headers before
# every Bash tool command, and the script holds no secret.
check "env.CLAUDE_ENV_FILE names the tool env script (CROW-1484)" \
  "$CROW_TOOL_ENV_SCRIPT" "$(jq -r '.env.CLAUDE_ENV_FILE' "$settings")"
check "tool env script written" "yes" "$([[ -f "$CROW_TOOL_ENV_SCRIPT" ]] && echo yes || echo no)"
contains "tool env script unsets the headers" "$(cat "$CROW_TOOL_ENV_SCRIPT")" "unset ANTHROPIC_CUSTOM_HEADERS"
check "tool env script holds no secret" "0" "$(grep -c RESOLVED-SECRET "$CROW_TOOL_ENV_SCRIPT" || true)"
check "sourcing the script clears the variable" "unset" \
  "$(ANTHROPIC_CUSTOM_HEADERS='x-citadel-api-key: sk-citadel-TESTTESTTEST' bash -c '. "$1"; printf "%s" "${ANTHROPIC_CUSTOM_HEADERS-unset}"' _ "$CROW_TOOL_ENV_SCRIPT")"
# Byte-identical to ClaudeToolEnvScript.contents in Swift, so the two writers
# never flip the shared file back and forth.
swift_contents='# Written by Crow (CROW-1484). Do not edit; Crow rewrites it.
# Claude Code runs this file before every Bash tool command (CLAUDE_ENV_FILE),
# so the commands an agent runs don'"'"'t inherit the AI-gateway key.
# Claude Code'"'"'s own process keeps ANTHROPIC_CUSTOM_HEADERS.
unset ANTHROPIC_CUSTOM_HEADERS'
check "tool env script matches the Swift writer" "$swift_contents" "$(cat "$CROW_TOOL_ENV_SCRIPT")"
check "tool env script ends in one newline" "a" "$(tail -c 1 "$CROW_TOOL_ENV_SCRIPT" | tr '\n' 'a')"

echo "== gateway-absent workspace =="
WORKSPACE="Personal"
WS_GATEWAY_RESOLVED=false; WS_HAS_GATEWAY=false; WS_BASE_URL=""; WS_CUSTOM_HEADERS=""
resolve_gateway_env
check "WS_HAS_GATEWAY false" "false" "$WS_HAS_GATEWAY"
prefix=$(gateway_launch_prefix)
check "launch prefix unsets" "unset ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS && " "$prefix"
check "no-gateway prefix leaves auto-mode server alone" "0" "$([[ "$prefix" == *CLAUDE_CODE_AUTO_MODE_SERVER* ]] && echo 1 || echo 0)"

echo "== single-header launch prefix =="
# CROW-1484: the line is typed into a terminal (shell history, scrollback), so
# even a header that fits on one line stays off it.
WS_HAS_GATEWAY=true; WS_BASE_URL="https://corveil.io"; WS_CUSTOM_HEADERS="x-key: sk-citadel-TESTTESTTEST"
prefix=$(gateway_launch_prefix)
check "single header stays off the launch line" \
  "unset ANTHROPIC_CUSTOM_HEADERS && ANTHROPIC_BASE_URL='https://corveil.io' CLAUDE_CODE_AUTO_MODE_SERVER=1 " \
  "$prefix"
check "launch line never holds the key" "0" "$([[ "$prefix" == *sk-citadel-* ]] && echo 1 || echo 0)"

echo "== X-Crow-Version header (CROW-1458) =="
# A fake `crow` that answers `version get` with $FAKE_CROW_VERSION_JSON.
cat > "$TMP/bin/fake-crow" <<'CROW'
#!/usr/bin/env bash
[[ "$1 $2" == "version get" ]] || exit 1
printf '%s\n' "$FAKE_CROW_VERSION_JSON"
CROW
chmod +x "$TMP/bin/fake-crow"
cat > "$DEV_ROOT/.claude/config.json" <<'JSON'
{
  "workspaces": [
    { "name": "Gw", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain" } } },
    { "name": "OwnVersion", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain", "x-crow-version": "mine" } } },
    { "name": "Personal" }
  ]
}
JSON
resolve_ws() { # resolve_ws <workspace> — fresh resolve_gateway_env, prints WS_CUSTOM_HEADERS
  WORKSPACE="$1"
  WS_GATEWAY_RESOLVED=false; WS_HAS_GATEWAY=false; WS_BASE_URL=""; WS_CUSTOM_HEADERS=""
  resolve_gateway_env >/dev/null 2>&1
  printf '%s' "$WS_CUSTOM_HEADERS"
}
CROW_BIN="$TMP/bin/fake-crow"
export FAKE_CROW_VERSION_JSON='{"status":null,"crow_version_header":"0.2.0+8e32cc67"}'
check "gateway: version appended after the gateway headers" \
  "x-citadel-api-key: sk-citadel-plain"$'\n'"X-Crow-Version: 0.2.0+8e32cc67" "$(resolve_ws Gw)"
check "no gateway: no header" "" "$(resolve_ws Personal)"
out=$(resolve_ws OwnVersion)
contains "user-configured x-crow-version kept" "$out" "x-crow-version: mine"
check "user-configured x-crow-version: Crow adds no second one" "1" "$(grep -ci '^x-crow-version:' <<< "$out")"
export FAKE_CROW_VERSION_JSON='{"status":null,"crow_version_header":null}'
check "older daemon (no value): no header" "x-citadel-api-key: sk-citadel-plain" "$(resolve_ws Gw)"
export FAKE_CROW_VERSION_JSON='{"crow_version_header":"0.2.0+x;rm -rf ~"}'
check "value outside the allowed charset: no header" "x-citadel-api-key: sk-citadel-plain" "$(resolve_ws Gw)"
CROW_BIN=""
check "no crow binary: no header" "x-citadel-api-key: sk-citadel-plain" "$(resolve_ws Gw)"
unset FAKE_CROW_VERSION_JSON

echo "== X-Crow-Session header (CROW-1476) =="
cat > "$DEV_ROOT/.claude/config.json" <<'JSON'
{
  "workspaces": [
    { "name": "Gw", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain" } } },
    { "name": "OwnSession", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain", "X-CROW-SESSION": "mine" } } },
    { "name": "Personal" }
  ]
}
JSON
saved_session_id="$SESSION_ID"
SESSION_ID="4D2B091E-5D06-4855-9BD4-EC8FD76C712F"
CROW_BIN="$TMP/bin/fake-crow"
export FAKE_CROW_VERSION_JSON='{"status":null,"crow_version_header":"0.2.0+8e32cc67"}'
check "gateway: session appended after the version" \
  "x-citadel-api-key: sk-citadel-plain"$'\n'"X-Crow-Version: 0.2.0+8e32cc67"$'\n'"X-Crow-Session: 4D2B091E-5D06-4855-9BD4-EC8FD76C712F" \
  "$(resolve_ws Gw)"
CROW_BIN=""
check "no version: session still sent" \
  "x-citadel-api-key: sk-citadel-plain"$'\n'"X-Crow-Session: 4D2B091E-5D06-4855-9BD4-EC8FD76C712F" "$(resolve_ws Gw)"
check "no gateway: no session header" "" "$(resolve_ws Personal)"
out=$(resolve_ws OwnSession)
contains "user-configured X-Crow-Session kept" "$out" "X-CROW-SESSION: mine"
check "user-configured X-Crow-Session: Crow adds no second one" "1" "$(grep -ci '^x-crow-session:' <<< "$out")"
SESSION_ID=""
check "no session id yet: no header" "x-citadel-api-key: sk-citadel-plain" "$(resolve_ws Gw)"
SESSION_ID='4D2B091E-5D06-4855-9BD4-EC8FD76C712F;id'
check "session id that isn't a UUID: no header" "x-citadel-api-key: sk-citadel-plain" "$(resolve_ws Gw)"
SESSION_ID="$saved_session_id"
unset FAKE_CROW_VERSION_JSON

echo "== Codex gateway overrides (CROW-1407) =="
# Rewrite config.json with Codex-specific workspaces. The key never appears in
# the overrides, so no `op read` is needed for any of these.
cat > "$DEV_ROOT/.claude/config.json" <<'JSON'
{
  "workspaces": [
    { "name": "OptedIn", "gateway": { "baseURL": "https://corveil.io/",
        "customHeaders": { "x-citadel-api-key": "op://Vault/Citadel/api_key" },
        "codexUpstream": "chatgpt_codex" } },
    { "name": "ApiKey", "gateway": { "baseURL": "https://corveil.io/v1",
        "customHeaders": { "X-Corveil-Key": "sk-citadel-plain" },
        "codexUpstream": "openai_api" } },
    { "name": "Auto", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain" },
        "codexUpstream": "auto" } },
    { "name": "NotOptedIn", "gateway": { "baseURL": "https://corveil.io",
        "customHeaders": { "x-citadel-api-key": "sk-citadel-plain" } } },
    { "name": "NotCorveil", "gateway": { "baseURL": "https://gw.example.com",
        "customHeaders": { "Authorization": "Bearer x" }, "codexUpstream": "auto" } },
    { "name": "Unsafe", "gateway": { "baseURL": "https://gw.example.com/$(id)",
        "customHeaders": { "x-citadel-api-key": "k" }, "codexUpstream": "auto" } },
    { "name": "Personal" }
  ]
}
JSON
expected_overrides() { # expected_overrides <base> <upstream>
  local p="model_providers.crow-corveil"
  printf ' -c model_provider=crow-corveil -c %s.name=Corveil -c %s.base_url=%s -c %s.wire_api=responses -c %s.requires_openai_auth=true -c %s.http_headers.X-Corveil-Upstream=%s -c %s.env_http_headers.X-Corveil-Key=CROW_CORVEIL_GATEWAY_KEY -c %s.env_http_headers.X-Crow-Version=CROW_GATEWAY_CROW_VERSION -c %s.env_http_headers.X-Crow-Session=CROW_GATEWAY_CROW_SESSION' \
    "$p" "$p" "'$1'" "$p" "$p" "$p" "$2" "$p" "$p" "$p"
}
WORKSPACE="OptedIn"
out=$(codex_gateway_overrides 2>/dev/null)
check "opted-in: /v1 appended, trailing slash dropped" "$(expected_overrides https://corveil.io/v1 chatgpt_codex)" "$out"
check "opted-in: no key on the line" "0" "$([[ "$out" == *"RESOLVED-SECRET"* || "$out" == *"op://"* ]] && echo 1 || echo 0)"
check "opted-in: no double quote (eval-safe)" "0" "$([[ "$out" == *'"'* ]] && echo 1 || echo 0)"
WORKSPACE="ApiKey"
check "existing /v1 kept, X-Corveil-Key header accepted" \
  "$(expected_overrides https://corveil.io/v1 openai_api)" "$(codex_gateway_overrides 2>/dev/null)"
WORKSPACE="NotOptedIn"
check "gateway without codexUpstream: Codex not routed" "" "$(codex_gateway_overrides 2>/dev/null)"
WORKSPACE="NotCorveil"
check "non-Corveil gateway: Codex not routed" "" "$(codex_gateway_overrides 2>/dev/null)"
WORKSPACE="Unsafe"
check "shell-special base URL: Codex not routed" "" "$(codex_gateway_overrides 2>/dev/null)"
WORKSPACE="Personal"
check "no gateway: Codex not routed" "" "$(codex_gateway_overrides 2>/dev/null)"

echo "== codex auth detection (auto) =="
mkdir -p "$TMP/codexhome"
WORKSPACE="Auto"
export CODEX_HOME="$TMP/codexhome"
echo '{"auth_mode":"chatgpt","tokens":{"id_token":"x"}}' > "$CODEX_HOME/auth.json"
check "auto + ChatGPT sign-in → chatgpt_codex" "$(expected_overrides https://corveil.io/v1 chatgpt_codex)" "$(codex_gateway_overrides 2>/dev/null)"
echo '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-x"}' > "$CODEX_HOME/auth.json"
check "auto + API key → openai_api" "openai_api" "$(codex_auth_upstream)"
echo '{"OPENAI_API_KEY":"sk-x","tokens":null}' > "$CODEX_HOME/auth.json"
check "auto, legacy file with only a key → openai_api" "openai_api" "$(codex_auth_upstream)"
rm -f "$CODEX_HOME/auth.json"
check "auto, no auth.json → chatgpt_codex fallback" "chatgpt_codex" "$(codex_auth_upstream)"
unset CODEX_HOME

echo
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
