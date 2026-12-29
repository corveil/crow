#!/bin/bash
# setup.sh — Deterministic workspace setup for Crow
#
# Called by the crow-workspace skill after the LLM resolves names,
# detects PRs, and composes the prompt content. This script handles
# all mechanical operations: git worktree creation, crow session
# setup, GitHub housekeeping, prompt file writing, and Claude Code launch.
#
# All output goes to stderr except the final JSON result on stdout.

set -uo pipefail
# NOTE: We intentionally do NOT use `set -e`. Each fallible command is
# handled explicitly with `if ! ...` or `|| die/log` so that we always
# emit structured JSON on failure instead of silently exiting.

# ─── Defaults ────────────────────────────────────────────────────────────────

DEV_ROOT=""
WORKSPACE=""
REPO=""
REPO_PATH=""
SLUG=""
BRANCH=""
WORKTREE_PATH=""
SESSION_NAME=""
PROVIDER=""
CLI_TOOL=""
HOST=""
TICKET_URL=""
TICKET_TITLE=""
TICKET_NUMBER=""
PR_NUMBER=""
PR_URL=""
PR_BRANCH=""
PROMPT_CONTENT=""
CLAUDE_BINARY=""
AGENT_BINARY=""
AGENT_KIND=""
SESSION_ID=""
PRIMARY=false
SKIP_LAUNCH=false
SKIP_ASSIGN=false
SKIP_PROJECT_STATUS=false
EXPLORE=false
# The session runs an epic's cascade (`crow start-work --cascade`).
CASCADE=false
BASE_BRANCH=""
# How the agent runs (#1622): --runtime terminal|sdk, or empty for the
# configured default. SESSION_RUNTIME is what crowd resolved for the session.
# SDK_AGENT_KIND is the agent an explicit --runtime sdk runs (crow#1872:
# claude-code, codex, opencode, grok or antigravity), resolved at parse_args;
# SESSION_AGENT_KIND is the agent crowd gave the session.
RUNTIME=""
SESSION_RUNTIME=""
SDK_AGENT_KIND=""
SESSION_AGENT_KIND=""
# This script has no terminal launch for Antigravity (crow#2044).
ANTIGRAVITY_SDK_OFF="Antigravity starts on the SDK runtime only, and that is off: turn it on for work sessions (crow agents set --sdk-runtime true --work-runtime sdk)"
ANTIGRAVITY_NEEDS_SDK="Antigravity starts on the SDK runtime only: pass --runtime sdk, or make it the default for work sessions (crow agents set --sdk-runtime true --work-runtime sdk)"
# An SDK session's model, effort and permission mode (crow#1988), passed to
# `crow new-session`, which checks them. Empty: the session's defaults.
MODEL=""
EFFORT=""
PERMISSION_MODE=""

# Runtime state
TERMINAL_ID=""
CROW_BIN=""

# Known errors this run retried, as JSON string elements (`"git-fetch"`). They
# go out as `retries` in the result; `crow start-work` adds its own to them.
RETRIES=""

# After a `new-session` crowd didn't answer (crow#1935): how long to wait for
# it to answer again, and the pause between checks, in seconds.
CROWD_WAIT=60
CROWD_POLL=2

# One `git fetch` at a time per clone (crow#1934): how long to wait for the
# clone's lock, and the pause before a failed fetch's one retry, in seconds.
FETCH_LOCK_WAIT=60
FETCH_RETRY_DELAY=1
# --origin-fetched: the caller fetched origin moments ago (`crow start-work`
# does, while it reads the ticket). --fetch-only: do that fetch, nothing else.
ORIGIN_FETCHED=false
FETCH_ONLY=false

# Assigning the ticket and moving its board card run beside the launch
# (start_housekeeping): how long one call may take, and how long to wait for
# the lot once the agent has started, in seconds.
HOUSEKEEPING_CALL_LIMIT=45
HOUSEKEEPING_WAIT=20
HOUSEKEEPING_PID=""
HOUSEKEEPING_LOG=""

# What went wrong without failing the run, as JSON string elements. They go out
# as `warnings` in the result.
WARNINGS=""

# Cached login-shell PATH (mirrors ShellEnvironment in Packages/CrowCore).
LOGIN_PATH=""
LOGIN_PATH_RESOLVED=false
JQ_MISSING_WARNED=false

# Resolved AI gateway for this workspace (populated by resolve_gateway_env).
WS_BASE_URL=""
WS_CUSTOM_HEADERS=""
WS_HAS_GATEWAY=false
WS_GATEWAY_RESOLVED=false

# The static script a gateway session's CLAUDE_ENV_FILE names (CROW-1484): Claude
# Code runs it before every Bash tool command, so tool subprocesses don't inherit
# the gateway key in ANTHROPIC_CUSTOM_HEADERS. Mirrors ClaudeToolEnvScript in
# Swift: same contents, same place (beside store.json in Crow's app-support dir,
# which Foundation puts under XDG_DATA_HOME on Linux). Tests point it at a temp file.
if [[ "$(uname -s)" == Darwin ]]; then
  CROW_TOOL_ENV_SCRIPT="$HOME/Library/Application Support/crow/crow-claude-tool-env.sh"
else
  CROW_TOOL_ENV_SCRIPT="${XDG_DATA_HOME:-$HOME/.local/share}/crow/crow-claude-tool-env.sh"
fi

# Resolved task provider for this workspace (populated by resolve_task_provider).
# The CODE provider lives in $PROVIDER (github/gitlab); the TASK provider may
# differ (e.g. github code + jira tasks). Empty until resolved; falls back to
# $PROVIDER. Used to skip GitHub issue housekeeping for Jira tickets (CROW-522).
TASK_PROVIDER=""
TASK_PROVIDER_RESOLVED=false

# Resolved per-session env injection for this workspace (CROW-543). Mirrors the
# gateway block above: resolve_session_env reads .sessionEnv from the workspace
# config, substitutes template tokens, and overlays any --session-env flags
# (flag wins). Stored as a newline-separated KEY=VALUE list; write_settings_local
# folds it into settings.local.json .env. CLI_SESSION_ENV holds the raw flag
# pairs collected during arg parse (templated later, alongside the config map).
WS_SESSION_ENV=""
WS_SESSION_ENV_RESOLVED=false
CLI_SESSION_ENV=""

# ─── Helpers ─────────────────────────────────────────────────────────────────

log() { echo "[setup.sh] $*" >&2; }

# Extract a JSON string value by key. Handles both compact and pretty-printed JSON.
# Usage: json_val "key" <<< "$json_string"
json_val() {
  local key="$1"
  # Normalize whitespace: collapse the JSON to one line, strip spaces around : and quotes
  tr -d '\n' | sed 's/[[:space:]]*:[[:space:]]*/:/g' | grep -o "\"$key\":\"[^\"]*\"" | cut -d'"' -f4 | head -1
}

# Extract the `readiness` of a specific terminal id from `crow list-terminals`
# JSON. Walks the flat per-terminal objects, finds the one carrying our id, and
# reads its readiness field. Usage: terminal_readiness "$tid" "$json"
#
# `crow` pretty-prints (`"readiness" : "agentLaunched"`), so the space around
# the colon is squeezed out first, as json_val does. Without that the grep never
# matched and every launch logged "not confirmed (last readiness='unknown')"
# while the terminal was in fact agentLaunched (CROW-1475).
terminal_readiness() {
  local tid="$1" json="$2"
  printf '%s' "$json" | tr -d '\n' | sed 's/[[:space:]]*:[[:space:]]*/:/g' \
    | grep -o '{[^{}]*}' | grep -i "\"$tid\"" \
    | grep -o '"readiness":"[^"]*"' | cut -d'"' -f4 | head -1
}

# True when `crow list-worktrees` reports at least one worktree with a
# non-empty branch. `json_val` only extracts strings; an empty
# `"worktrees":[]` array yields nothing. Used to default `--primary` on
# the first worktree and to refuse launch without a registered row (CROW-1218).
session_has_registered_worktree() {
  [[ -n "$SESSION_ID" ]] || return 1
  local result
  result=$("$CROW_BIN" list-worktrees --session "$SESSION_ID" 2>/dev/null) || return 1
  local branch
  branch=$(json_val "branch" <<< "$result")
  [[ -n "$branch" ]]
}

# POSIX single-quote an arg so it's safe to interpolate into a shell command.
# Mirrors Swift's shellQuote() in ClaudeLaunchArgs: wraps value in '...' and
# escapes embedded single-quotes as '\''.
posix_quote() {
  local s=${1//\'/\'\\\'\'}
  printf "'%s'" "$s"
}

# Bash prefix that reads a prompt file into `_CROW_P`, then evals a command
# prefix with the prompt as the final argv — safe for quotes, $, and newlines.
# Avoid "$(cat path)" inside double quotes (#957).
# Mirrors Swift ShellLaunchArgs.evalPromptLaunch.
eval_prompt_launch() {
  printf '_CROW_P=$(< %s); eval "%s $(printf '"'"'%%q'"'"' \"$_CROW_P\")"' \
    "$(posix_quote "$2")" "$1"
}

# Read the global remoteControlEnabled flag from {devRoot}/.claude/config.json.
# Returns 0 if true, 1 otherwise. Missing file / malformed JSON / missing
# key all default to 1 (off), matching AppConfig's decodeIfPresent behavior.
is_remote_control_enabled() {
  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 1
  tr -d '\n' < "$config_path" \
    | grep -qE '"remoteControlEnabled"[[:space:]]*:[[:space:]]*true'
}

# Read the coderViewAutoPermissionMode flag from {devRoot}/.claude/config.json.
# Returns 0 if true, 1 otherwise. Missing file / malformed JSON / missing
# key all default to 1 (off — plan mode), matching AppConfig's decodeIfPresent
# behavior (#586).
is_coder_view_auto_permission_enabled() {
  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 1
  tr -d '\n' < "$config_path" \
    | grep -qE '"coderViewAutoPermissionMode"[[:space:]]*:[[:space:]]*true'
}

# Read the attributionTrailers flag from {devRoot}/.claude/config.json.
# Defaults to 0 (on) when the file is missing, malformed, or the key is
# absent — matches AppConfig's decodeIfPresent default. Returns 1 only
# when the key is explicitly set to false.
is_attribution_trailers_enabled() {
  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 0
  if tr -d '\n' < "$config_path" \
    | grep -qE '"attributionTrailers"[[:space:]]*:[[:space:]]*false'; then
    return 1
  fi
  return 0
}

# Resolve the agent kind for a given SessionKind raw value, mirroring
# AppConfig.agentKind(for:) in Packages/CrowCore — agentsByKind[<kind>]
# wins, falling back to defaultAgentKind, falling back to claude-code.
# The crow-workspace skill is for `work` (coding) sessions.
read_agent_kind_from_config() {
  local session_kind="${1:-work}"
  local cfg="$DEV_ROOT/.claude/config.json"
  [[ -f "$cfg" ]] || { echo "claude-code"; return; }

  local flat
  flat=$(tr -d '\n' < "$cfg")

  # agentsByKind["<kind>"]: find the agentsByKind object body, then the key.
  local override
  override=$(printf '%s' "$flat" \
    | grep -oE "\"agentsByKind\"[[:space:]]*:[[:space:]]*\{[^}]*\}" \
    | grep -oE "\"$session_kind\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" \
    | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
  if [[ -n "$override" ]]; then echo "$override"; return; fi

  # Fall back to defaultAgentKind.
  local def
  def=$(printf '%s' "$flat" \
    | grep -oE "\"defaultAgentKind\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" \
    | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
  echo "${def:-claude-code}"
}

# Map an AGENT_KIND raw value to its human-readable display name. Mirrors
# CrowAttribution.knownDisplayNames in Packages/CrowCore. Used by
# write_settings_local to bake the resolved name into `attribution.commit`
# as a literal string — Claude Code's settings.local.json is JSON, not a
# shell context, so shell parameter expansion never fires there (#447).
agent_display_name() {
  case "${1:-claude-code}" in
    claude-code) echo "Claude Code" ;;
    cursor)      echo "Cursor" ;;
    codex)       echo "OpenAI Codex" ;;
    opencode)    echo "OpenCode" ;;
    grok)        echo "Grok Build" ;;
    antigravity) echo "Antigravity" ;;
    muse)        echo "Muse Code" ;;
    *)           echo "Claude Code" ;;
  esac
}

# The `X-Crow-Version` value the running daemon sends to gateways (CROW-1458),
# read from `crow version get`. Prints nothing when the daemon reports none (an
# older crowd) or the value has a character outside [A-Za-z0-9._+-]; the caller
# then adds no header.
crow_version_header() {
  [[ -n "$CROW_BIN" ]] || return 0
  local v
  v=$("$CROW_BIN" version get 2>/dev/null | jq -r '.crow_version_header // empty' 2>/dev/null) || return 0
  if [[ "$v" =~ ^[A-Za-z0-9._+-]+$ ]]; then printf '%s' "$v"; fi
  return 0
}

# Resolve this workspace's AI gateway from {devRoot}/.claude/config.json (CROW-402).
# Populates WS_BASE_URL / WS_CUSTOM_HEADERS and sets WS_HAS_GATEWAY=true when a
# gateway is configured. Header values prefixed `op://` are resolved via the
# 1Password CLI (`op read`); any other value is used literally. Idempotent — the
# expensive `op read` only runs once. Never logs the resolved header values.
resolve_gateway_env() {
  [[ "$WS_GATEWAY_RESOLVED" == true ]] && return 0
  WS_GATEWAY_RESOLVED=true

  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 0
  command -v jq >/dev/null 2>&1 || { log "jq not found; skipping gateway resolution"; return 0; }

  local gateway
  gateway=$(jq -c --arg name "$WORKSPACE" \
    '.workspaces[]? | select(.name == $name) | .gateway // empty' \
    "$config_path" 2>/dev/null) || return 0
  [[ -n "$gateway" && "$gateway" != "null" ]] || return 0

  local base_url
  base_url=$(jq -r '.baseURL // ""' <<< "$gateway")
  [[ -n "$base_url" ]] || return 0

  # Resolve each header value and join as newline-separated "Name: Value".
  local headers="" name value resolved
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    value=$(jq -r --arg k "$name" '.customHeaders[$k]' <<< "$gateway")
    if [[ "$value" == op://* ]]; then
      if ! resolved=$(op read "$value" 2>/dev/null); then
        log "Gateway: failed to resolve secret reference for header '$name' (op read failed); dropping it"
        continue
      fi
      value="$resolved"
    fi
    [[ -n "$headers" ]] && headers+=$'\n'
    headers+="$name: $value"
  done < <(jq -r '.customHeaders | keys[]' <<< "$gateway" 2>/dev/null)

  # CROW-1458: tell the gateway which Crow build this is — mirrors
  # GatewayResolver.resolve in Swift. Appended after the sorted gateway headers,
  # and skipped when the gateway names X-Crow-Version itself (the user's value
  # wins; never sent twice).
  local crow_version
  crow_version=$(crow_version_header)
  if [[ -n "$crow_version" ]] && ! jq -e '[(.customHeaders // {}) | keys[] | ascii_downcase
      | select(. == "x-crow-version")] | length > 0' <<< "$gateway" >/dev/null 2>&1; then
    [[ -n "$headers" ]] && headers+=$'\n'
    headers+="X-Crow-Version: $crow_version"
  fi

  # CROW-1476: name the Crow session too, so a gateway's request log maps back
  # to it. Same rules: a UUID only, after X-Crow-Version, and skipped when the
  # gateway names X-Crow-Session itself. No session id yet means no header.
  if [[ "$SESSION_ID" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] \
      && ! jq -e '[(.customHeaders // {}) | keys[] | ascii_downcase
      | select(. == "x-crow-session")] | length > 0' <<< "$gateway" >/dev/null 2>&1; then
    [[ -n "$headers" ]] && headers+=$'\n'
    headers+="X-Crow-Session: $SESSION_ID"
  fi

  WS_BASE_URL="$base_url"
  WS_CUSTOM_HEADERS="$headers"
  WS_HAS_GATEWAY=true
  log "Gateway: routing this workspace through $base_url"
}

# Populate TASK_PROVIDER from this workspace's config.json entry (CROW-522).
# Mirrors AppConfig.derivedTaskProvider: the explicit `taskProvider` when set,
# otherwise the code `provider`. Falls back to $PROVIDER when config/jq is
# unavailable. Idempotent.
resolve_task_provider() {
  [[ "$TASK_PROVIDER_RESOLVED" == true ]] && return 0
  TASK_PROVIDER_RESOLVED=true
  TASK_PROVIDER="$PROVIDER"

  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local tp
  tp=$(jq -r --arg name "$WORKSPACE" \
    '.workspaces[]? | select(.name == $name) | (.taskProvider // .provider) // empty' \
    "$config_path" 2>/dev/null) || return 0
  [[ -n "$tp" && "$tp" != "null" ]] && TASK_PROVIDER="$tp"
}

# Substitute the small whitelist of {{token}} placeholders in a session-env value
# against the resolved setup.sh vars (CROW-543). Unknown tokens are left
# untouched. Uses bash parameter-expansion replacement (bash 3.2 safe); the
# result is later baked into JSON via `jq --arg`, so embedded quotes/specials are
# never a shell or JSON injection risk. Usage: substitute_session_env_tokens VALUE
substitute_session_env_tokens() {
  local v="$1"
  v="${v//\{\{session_name\}\}/$SESSION_NAME}"
  v="${v//\{\{slug\}\}/$SLUG}"
  v="${v//\{\{branch\}\}/$BRANCH}"
  v="${v//\{\{ticket_number\}\}/$TICKET_NUMBER}"
  v="${v//\{\{repo\}\}/$REPO}"
  v="${v//\{\{workspace\}\}/$WORKSPACE}"
  v="${v//\{\{worktree_path\}\}/$WORKTREE_PATH}"
  v="${v//\{\{ticket_url\}\}/$TICKET_URL}"
  printf '%s' "$v"
}

# Resolve this workspace's generic per-session env injection (CROW-543). Sibling
# of resolve_gateway_env: reads the optional `.sessionEnv` map from this
# workspace's config.json entry, substitutes template tokens, then overlays any
# repeatable --session-env KEY=VALUE flags (CLI_SESSION_ENV). Config pairs are
# emitted first and flag pairs last, so the last-write-wins jq merge in
# write_settings_local makes the flag value win for a duplicate key. Result is a
# newline-separated KEY=VALUE list in WS_SESSION_ENV. Fail-open: missing config /
# no jq → only the flags (if any). Idempotent. Never logs values (a session-env
# value may carry a secret) — only the injected key names.
resolve_session_env() {
  [[ "$WS_SESSION_ENV_RESOLVED" == true ]] && return 0
  WS_SESSION_ENV_RESOLVED=true

  local pairs="" kv key value

  # 1. Per-workspace config map (.workspaces[].sessionEnv), if present.
  local config_path="$DEV_ROOT/.claude/config.json"
  if [[ -f "$config_path" ]] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r kv; do
      [[ -n "$kv" ]] || continue
      key="${kv%%=*}"
      value="${kv#*=}"
      value=$(substitute_session_env_tokens "$value")
      [[ -n "$pairs" ]] && pairs+=$'\n'
      pairs+="$key=$value"
    done < <(jq -r --arg name "$WORKSPACE" \
      '.workspaces[]? | select(.name == $name) | .sessionEnv // {} | to_entries[] | "\(.key)=\(.value)"' \
      "$config_path" 2>/dev/null)
  fi

  # 2. --session-env flags overlaid on top (flag wins via later jq write).
  while IFS= read -r kv; do
    [[ -n "$kv" ]] || continue
    key="${kv%%=*}"
    value="${kv#*=}"
    value=$(substitute_session_env_tokens "$value")
    [[ -n "$pairs" ]] && pairs+=$'\n'
    pairs+="$key=$value"
  done <<< "$CLI_SESSION_ENV"

  WS_SESSION_ENV="$pairs"
  if [[ -n "$WS_SESSION_ENV" ]]; then
    # Log key names only — never the values.
    local names=""
    while IFS= read -r kv; do
      [[ -n "$kv" ]] || continue
      [[ -n "$names" ]] && names+=", "
      names+="${kv%%=*}"
    done <<< "$WS_SESSION_ENV"
    log "Session env: injecting into settings.local.json .env: $names"
  fi
}

# Build the shell prefix that applies (or clears) the gateway env vars on the
# `claude` launch line — mirrors ClaudeLaunchArgs.gatewayEnvPrefix in Swift.
# Gateway absent → `unset … && ` so a no-gateway workspace doesn't inherit a
# sibling's or ~/.zshrc's gateway. Gateway present → `unset
# ANTHROPIC_CUSTOM_HEADERS && ANTHROPIC_BASE_URL='…' `. The headers never ride
# this line (CROW-1484): they carry the gateway key, and the line is typed into
# a terminal, so it would land in shell history and scrollback.
# settings.local.json carries them; the unset keeps the gateway's baseURL from
# being paired with a stale ~/.zshrc-inherited header value.
# Every gateway branch also sets CLAUDE_CODE_AUTO_MODE_SERVER=1 (CROW-1426): on
# Claude Code >= 2.1.319 a call the server can't check is asked about or denied
# behind a gateway, so keep the server-side check on even when the user's shell
# sets CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS. Launch line only, never
# settings.local.json, so the operator's own ~/.claude/settings.json `=0` wins.
gateway_launch_prefix() {
  if [[ "$WS_HAS_GATEWAY" != true ]]; then
    printf 'unset ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS && '
    return 0
  fi
  printf 'unset ANTHROPIC_CUSTOM_HEADERS && ANTHROPIC_BASE_URL=%s CLAUDE_CODE_AUTO_MODE_SERVER=1 ' \
    "$(posix_quote "$WS_BASE_URL")"
}

# Write the static tool env script (CROW-1484) unless it already matches.
# Mirrors ClaudeToolEnvScript.ensure in Swift. Holds no secret. Returns non-zero
# when it can't be written; the caller still names it in CLAUDE_ENV_FILE, which
# Claude Code skips silently when the file is missing.
ensure_tool_env_script() {
  local want
  want="# Written by Crow (CROW-1484). Do not edit; Crow rewrites it.
# Claude Code runs this file before every Bash tool command (CLAUDE_ENV_FILE),
# so the commands an agent runs don't inherit the AI-gateway key.
# Claude Code's own process keeps ANTHROPIC_CUSTOM_HEADERS.
unset ANTHROPIC_CUSTOM_HEADERS"
  if [[ -f "$CROW_TOOL_ENV_SCRIPT" ]] && [[ "$(cat "$CROW_TOOL_ENV_SCRIPT")" == "$want" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$CROW_TOOL_ENV_SCRIPT")" 2>/dev/null || return 1
  local tmp="$CROW_TOOL_ENV_SCRIPT.tmp.$$"
  printf '%s\n' "$want" > "$tmp" 2>/dev/null && mv -f "$tmp" "$CROW_TOOL_ENV_SCRIPT" 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null
  return 1
}

# How Codex is signed in, as a Corveil upstream (CROW-1407). Mirrors
# CodexGatewayArgs.readAuthMode in Swift: `auth_mode` in $CODEX_HOME/auth.json
# wins, then whichever credential is populated; unknown → chatgpt_codex (a
# wrong guess is a loud 401 at the gateway, never a silent bypass). Reads the
# mode only — never prints a token.
codex_auth_upstream() {
  local auth="${CODEX_HOME:-$HOME/.codex}/auth.json" mode=""
  if [[ -f "$auth" ]]; then
    mode=$(jq -r '(.auth_mode // "") | ascii_downcase' "$auth" 2>/dev/null) || mode=""
    if [[ "$mode" == *chatgpt* ]]; then echo chatgpt_codex; return 0; fi
    if [[ "$mode" == *api* ]]; then echo openai_api; return 0; fi
    if jq -e '.tokens | type == "object"' "$auth" >/dev/null 2>&1; then echo chatgpt_codex; return 0; fi
    if jq -e '(.OPENAI_API_KEY // "") | length > 0' "$auth" >/dev/null 2>&1; then echo openai_api; return 0; fi
  fi
  echo chatgpt_codex
}

# The `-c` overrides that route Codex through this workspace's Corveil gateway
# (CROW-1407) — mirrors CodexGatewayArgs.configOverrides in Swift; keep the two
# byte-identical. Prints nothing (Codex launches exactly as before) unless the
# gateway opted Codex in (`codexUpstream`) and carries a Corveil key header.
#
# The KEY IS NOT HERE. The overrides name the env var Codex reads it from
# (`env_http_headers`), and the daemon types `export CROW_CORVEIL_GATEWAY_KEY=… &&`
# into the pane when it pastes this command — so the key never rides in
# `crow new-terminal --command`'s argv. That is also why this needs no `op read`.
# X-Crow-Version (CROW-1458) is read from an env var the same way, exported in
# that same paste-time statement, so the build is current at every relaunch.
# X-Crow-Session (CROW-1476) likewise: the daemon exports the session id beside
# the key when it pastes the command.
# No `"` anywhere: the result sits inside eval_prompt_launch's `eval "…"`.
codex_gateway_overrides() {
  local config_path="$DEV_ROOT/.claude/config.json"
  [[ -f "$config_path" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local gateway
  gateway=$(jq -c --arg name "$WORKSPACE" \
    '.workspaces[]? | select(.name == $name) | .gateway // empty' \
    "$config_path" 2>/dev/null) || return 0
  [[ -n "$gateway" && "$gateway" != "null" ]] || return 0

  local mode
  mode=$(jq -r '.codexUpstream // ""' <<< "$gateway")
  [[ -n "$mode" ]] || return 0

  local key_headers
  key_headers=$(jq -r '[(.customHeaders // {}) | keys[] | ascii_downcase
    | select(. == "x-citadel-api-key" or . == "x-corveil-key")] | length' <<< "$gateway")
  if [[ "$key_headers" == "0" ]]; then
    log "Codex gateway: not routed — the gateway has no x-citadel-api-key / X-Corveil-Key header"
    return 0
  fi

  local base
  base=$(jq -r '.baseURL // ""' <<< "$gateway")
  base="${base#"${base%%[![:space:]]*}"}"
  base="${base%"${base##*[![:space:]]}"}"
  while [[ "$base" == */ ]]; do base="${base%/}"; done
  [[ -n "$base" ]] || return 0
  local unsafe='["$`\\!'"'"'[:space:][:cntrl:]]'
  if [[ "$base" =~ $unsafe ]]; then
    log "Codex gateway: not routed — the gateway base URL contains shell-special characters"
    return 0
  fi
  [[ "$base" == */v1 ]] || base="$base/v1"

  local upstream
  case "$mode" in
    chatgpt_codex|openai_api) upstream="$mode" ;;
    auto) upstream=$(codex_auth_upstream) ;;
    *) log "Codex gateway: not routed — unknown codexUpstream '$mode'"; return 0 ;;
  esac

  local p="model_providers.crow-corveil"
  printf ' -c model_provider=crow-corveil -c %s.name=Corveil -c %s.base_url=%s -c %s.wire_api=responses -c %s.requires_openai_auth=true -c %s.http_headers.X-Corveil-Upstream=%s -c %s.env_http_headers.X-Corveil-Key=CROW_CORVEIL_GATEWAY_KEY -c %s.env_http_headers.X-Crow-Version=CROW_GATEWAY_CROW_VERSION -c %s.env_http_headers.X-Crow-Session=CROW_GATEWAY_CROW_SESSION' \
    "$p" "$p" "$(posix_quote "$base")" "$p" "$p" "$p" "$upstream" "$p" "$p" "$p"
  log "Codex gateway: routing through $base (X-Corveil-Upstream: $upstream)"
}

# The text of a JSON string. It can hold any tool's output, so backslashes are
# escaped too and control characters become spaces: either would make the
# result invalid JSON.
json_escape() {
  printf '%s' "$1" | LC_ALL=C tr '\000-\037' ' ' | LC_ALL=C sed 's/\\/\\\\/g; s/"/\\"/g'
}

die() {
  local step="$1" msg="$2"
  local partial=""
  if [[ -n "$SESSION_ID" ]]; then
    partial=", \"partial\": {\"session_id\": \"$SESSION_ID\"}"
  fi
  printf '{"status":"error","step":"%s","message":"%s"%s%s}\n' \
    "$step" \
    "$(json_escape "$msg")" \
    "$partial" \
    "$(retries_field)"
  exit 1
}

# The result's `retries` field, or nothing when nothing was retried.
retries_field() {
  [[ -z "$RETRIES" ]] || printf ', "retries": [%s]' "$RETRIES"
}

# Add one line to the result's `warnings`.
add_warning() {
  WARNINGS="${WARNINGS:+$WARNINGS, }\"$(json_escape "$1")\""
}

# The result's `warnings` field, or nothing when there are none.
warnings_field() {
  [[ -z "$WARNINGS" ]] || printf ', "warnings": [%s]' "$WARNINGS"
}

# Run a command for at most HOUSEKEEPING_CALL_LIMIT seconds, then stop it and
# return 124. `gh` has no timeout of its own, macOS has no timeout(1), and Go
# programs ignore the SIGALRM a perl `alarm` would send. The command gets its
# own process group (`set -m`), so whatever it started stops with it.
run_bounded() {
  local limit="$HOUSEKEEPING_CALL_LIMIT" pid watcher status=0
  set -m
  "$@" </dev/null &
  pid=$!
  ( sleep "$limit"; kill -TERM -- "-$pid"; sleep 2; kill -KILL -- "-$pid" ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  set +m
  wait "$pid" 2>/dev/null || status=$?
  kill -TERM -- "-$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  if [[ "$status" -eq 143 || "$status" -eq 137 ]]; then
    log "$1 ${2:-} didn't answer within ${limit}s; stopped it"
    return 124
  fi
  return "$status"
}

# ─── Argument Parsing ────────────────────────────────────────────────────────

usage() {
  cat >&2 <<'EOF'
Usage: setup.sh [OPTIONS]

Required:
  --dev-root <path>          Development root directory
  --workspace <name>         Workspace name (e.g. Corveil)
  --repo <name>              Repository name
  --repo-path <path>         Main repo clone path
  --slug <slug>              LLM-generated slug (e.g. 104-global-terminals)
  --branch <branch>          Target branch name
  --worktree-path <path>     Target worktree path
  --session-name <name>      Crow session name
  --provider <github|gitlab> Git provider
  --cli <gh|glab>            CLI tool

Optional:
  --host <hostname>          GitLab host (required for gitlab)
  --ticket-url <url>         Issue/ticket URL
  --ticket-title <title>     Ticket title
  --ticket-number <number>   Ticket number
  --pr-number <number>       Existing PR number
  --pr-url <url>             Existing PR URL
  --pr-branch <branch>       Existing PR branch name
  --prompt-content <path>    Path to LLM-written prompt file
  --agent-kind <kind>        Coding agent: claude-code | cursor | codex | opencode | grok | antigravity | muse.
                             antigravity runs on the SDK runtime only (--runtime sdk).
                             Defaults to agentsByKind["work"] then
                             defaultAgentKind from {devRoot}/.claude/config.json
                             (final fallback: claude-code).
  --agent-binary <path>      Full path to the selected agent's binary.
  --claude-binary <path>     [deprecated alias] Same as --agent-binary; only
                             honored when the resolved agent is claude-code.
  --runtime <terminal|sdk>   How the agent runs. sdk starts the agent on the
                             Agent SDK runtime (no terminal); it needs the SDK
                             runtime on and claude-code, codex, opencode, grok or
                             antigravity, and takes no --agent-binary / --claude-binary. Defaults to the
                             configured runtime for work sessions.
  --model <model>            The SDK session's model.
  --effort <level>           The SDK session's effort level.
  --permission-mode <mode>   The SDK session's permission mode: plan | default |
                             acceptEdits | auto. These three are refused for a
                             session that runs in a terminal.
  --session-id <uuid>        Existing session ID (for secondary repos)
  --session-env KEY=VALUE    Inject KEY=VALUE into the new session's per-worktree
                             .claude/settings.local.json .env (repeatable).
                             Merged on top of this workspace's sessionEnv config
                             map (flag wins for a duplicate key). VALUE may use
                             template tokens: {{session_name}} {{slug}} {{branch}}
                             {{ticket_number}} {{repo}} {{workspace}}
                             {{worktree_path}} {{ticket_url}}.
  --base-branch <branch>     Default base branch (auto-detected from origin/HEAD if omitted)
  --primary                  Mark worktree as primary (default for the session's first worktree)
  --skip-launch              Skip agent launch
  --skip-assign              Skip auto-assign
  --skip-project-status      Skip project status mutation
  --origin-fetched           The caller just fetched origin in --repo-path, so
                             don't fetch it again unless a branch is missing
  --fetch-only               Fetch origin in --repo-path (the only argument it
                             needs), one at a time per clone, and exit
  --explore                  Exploration session (read/explain seed; skips assign + board status)
  --cascade                  An epic's cascade session: marks it, never uses a PR's
                             branch, and pre-approves the commands the cascade runs
  --help                     Show this help
EOF
  exit 0
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dev-root)          DEV_ROOT="$2"; shift 2 ;;
      --workspace)         WORKSPACE="$2"; shift 2 ;;
      --repo)              REPO="$2"; shift 2 ;;
      --repo-path)         REPO_PATH="$2"; shift 2 ;;
      --slug)              SLUG="$2"; shift 2 ;;
      --branch)            BRANCH="$2"; shift 2 ;;
      --worktree-path)     WORKTREE_PATH="$2"; shift 2 ;;
      --session-name)      SESSION_NAME="$2"; shift 2 ;;
      --provider)          PROVIDER="$2"; shift 2 ;;
      --cli)               CLI_TOOL="$2"; shift 2 ;;
      --host)              HOST="$2"; shift 2 ;;
      --ticket-url)        TICKET_URL="$2"; shift 2 ;;
      --ticket-title)      TICKET_TITLE="$2"; shift 2 ;;
      --ticket-number)     TICKET_NUMBER="$2"; shift 2 ;;
      --pr-number)         PR_NUMBER="$2"; shift 2 ;;
      --pr-url)            PR_URL="$2"; shift 2 ;;
      --pr-branch)         PR_BRANCH="$2"; shift 2 ;;
      --prompt-content)    PROMPT_CONTENT="$2"; shift 2 ;;
      --agent-kind)        AGENT_KIND="$2"; shift 2 ;;
      --agent-binary)      AGENT_BINARY="$2"; shift 2 ;;
      --claude-binary)     CLAUDE_BINARY="$2"; shift 2 ;;
      --runtime)           RUNTIME="$2"; shift 2 ;;
      --model)             MODEL="$2"; shift 2 ;;
      --effort)            EFFORT="$2"; shift 2 ;;
      --permission-mode)   PERMISSION_MODE="$2"; shift 2 ;;
      --session-id)        SESSION_ID="$2"; shift 2 ;;
      --session-env)
        [[ "$2" == *=* ]] || die "parse_args" "--session-env expects KEY=VALUE, got: $2"
        [[ -n "$CLI_SESSION_ENV" ]] && CLI_SESSION_ENV+=$'\n'
        CLI_SESSION_ENV+="$2"; shift 2 ;;
      --base-branch)       BASE_BRANCH="$2"; shift 2 ;;
      --primary)           PRIMARY=true; shift ;;
      --skip-launch)       SKIP_LAUNCH=true; shift ;;
      --skip-assign)       SKIP_ASSIGN=true; shift ;;
      --skip-project-status) SKIP_PROJECT_STATUS=true; shift ;;
      --explore)           EXPLORE=true; shift ;;
      --cascade)           CASCADE=true; shift ;;
      --origin-fetched)    ORIGIN_FETCHED=true; shift ;;
      --fetch-only)        FETCH_ONLY=true; shift ;;
      --help)              usage ;;
      *)                   die "parse_args" "Unknown argument: $1" ;;
    esac
  done

  if [[ "$FETCH_ONLY" == true ]]; then
    [[ -n "$REPO_PATH" ]] || die "parse_args" "Missing required arguments: --repo-path"
    return
  fi

  # Validate required args
  local missing=()
  [[ -z "$DEV_ROOT" ]]      && missing+=("--dev-root")
  [[ -z "$WORKSPACE" ]]     && missing+=("--workspace")
  [[ -z "$REPO" ]]          && missing+=("--repo")
  [[ -z "$REPO_PATH" ]]     && missing+=("--repo-path")
  [[ -z "$SLUG" ]]          && missing+=("--slug")
  [[ -z "$BRANCH" ]]        && missing+=("--branch")
  [[ -z "$WORKTREE_PATH" ]] && missing+=("--worktree-path")
  [[ -z "$SESSION_NAME" ]]  && missing+=("--session-name")
  [[ -z "$PROVIDER" ]]      && missing+=("--provider")
  [[ -z "$CLI_TOOL" ]]      && missing+=("--cli")

  if [[ ${#missing[@]} -gt 0 ]]; then
    die "parse_args" "Missing required arguments: ${missing[*]}"
  fi

  # Validate --agent-kind early so bad values fail fast rather than at launch.
  if [[ -n "$AGENT_KIND" ]]; then
    case "$AGENT_KIND" in
      claude-code|cursor|codex|opencode|grok|antigravity|muse) ;;
      *) die "parse_args" "Unknown --agent-kind: $AGENT_KIND (expected claude-code | cursor | codex | opencode | grok | antigravity | muse)" ;;
    esac
  fi

  # --runtime (#1622). sdk is refused here, before anything is created, unless
  # the agent is Claude Code, Codex (crow#1872), OpenCode (crow#2037), Grok Build
  # (crow#2042) or Antigravity (crow#2044): the agent kind is resolved now (flag,
  # then config), not at launch. The SDK runner's binary comes from Crow's config, so a binary
  # override has nothing to apply to.
  if [[ -n "$RUNTIME" ]]; then
    case "$RUNTIME" in
      terminal|sdk) ;;
      *) die "parse_args" "Unknown --runtime: $RUNTIME (expected terminal | sdk)" ;;
    esac
  fi
  if [[ "$RUNTIME" == "terminal" ]]; then
    local terminal_kind="$AGENT_KIND"
    [[ -n "$terminal_kind" ]] || terminal_kind=$(read_agent_kind_from_config "work")
    [[ "$terminal_kind" != "antigravity" ]] || die "parse_args" "$ANTIGRAVITY_NEEDS_SDK"
  fi
  if [[ "$RUNTIME" == "sdk" ]]; then
    local sdk_kind="$AGENT_KIND"
    [[ -n "$sdk_kind" ]] || sdk_kind=$(read_agent_kind_from_config "work")
    case "$sdk_kind" in
      claude-code|codex|opencode|grok|antigravity) SDK_AGENT_KIND="$sdk_kind" ;;
      *) die "parse_args" "--runtime sdk runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only; the agent kind is $sdk_kind" ;;
    esac
    if [[ -n "$AGENT_BINARY" || -n "$CLAUDE_BINARY" ]]; then
      die "parse_args" "--runtime sdk takes no --agent-binary or --claude-binary: the SDK runtime's agent binary comes from Crow's config (defaults.binaries)"
    fi
  fi

  # Explore sessions must not claim the ticket as in-progress work, and must
  # not attach to an existing PR branch (CROW-1149). The skill is told not to
  # pass --pr-*; clearing here is defense in depth.
  if [[ "$EXPLORE" == "true" ]]; then
    SKIP_ASSIGN=true
    SKIP_PROJECT_STATUS=true
    PR_BRANCH=""
    PR_URL=""
    PR_NUMBER=""
  fi

  # A cascade session opens no PR, and a sub-ticket's PR can name the epic.
  if [[ "$CASCADE" == "true" ]]; then
    [[ "$EXPLORE" != "true" ]] || die "parse_args" "--cascade can't be combined with --explore"
    PR_BRANCH=""
    PR_URL=""
    PR_NUMBER=""
  fi
}

# ─── Binary discovery (mirrors CodingAgent.findBinary / findCrowBinary) ──────

# Resolve the user's login-shell PATH once. Crow terminals get a full PATH via
# crow-shell-wrapper; external agents (Cursor, Codex, OpenCode) often inherit a
# minimal PATH, so setup.sh must probe the login shell the same way Crow.app does
# (ShellEnvironment.resolveFromLoginShell — CROW-484).
resolve_login_path() {
  [[ "$LOGIN_PATH_RESOLVED" == true ]] && return 0
  LOGIN_PATH_RESOLVED=true
  local shell="${SHELL:-/bin/zsh}" path tmp pid i
  tmp=$(mktemp)
  (
    "$shell" -lc 'echo $PATH' 2>/dev/null \
      | awk 'NF { line=$0 } END { print line }'
  ) > "$tmp" 2>&1 &
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null && [[ $i -lt 50 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$tmp"
    log "login-shell PATH resolution timed out after 5s; using fallback PATH"
  else
    path=$(cat "$tmp" 2>/dev/null || true)
    rm -f "$tmp"
    path="${path//[$'\r\n']/}"
    if [[ -n "$path" ]]; then
      LOGIN_PATH="$path"
      return 0
    fi
  fi
  # Fallback: append well-known dirs to inherited PATH (ShellEnvironment.fallbackPATH).
  local current="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
  local additions=()
  local dir
  for dir in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin "$HOME/.local/bin"; do
    case ":$current:" in *":$dir:"*) ;; *) additions+=("$dir") ;; esac
  done
  if [[ ${#additions[@]} -gt 0 ]]; then
    LOGIN_PATH="${current}:$(IFS=:; echo "${additions[*]}")"
  else
    LOGIN_PATH="$current"
  fi
}

# Walk a PATH string left-to-right for an executable named $token.
find_on_path() {
  local token="$1" path_str="$2" dir candidate
  [[ -n "$token" && -n "$path_str" ]] || return 1
  local old_ifs="$IFS"
  IFS=':'
  for dir in $path_str; do
    [[ -n "$dir" ]] || continue
    candidate="$dir/$token"
    if [[ -x "$candidate" ]]; then
      IFS="$old_ifs"
      echo "$candidate"
      return 0
    fi
  done
  IFS="$old_ifs"
  return 1
}

# Read defaults.binaries.<key> from {devRoot}/.claude/config.json when jq is
# available. Echoes the trimmed path, or empty when unset / missing / invalid.
binary_from_config() {
  local key="$1" config_path="${DEV_ROOT:+$DEV_ROOT/.claude/config.json}"
  [[ -n "$config_path" && -f "$config_path" ]] || return 0
  if ! command -v jq >/dev/null 2>&1; then
    if [[ "$JQ_MISSING_WARNED" != true ]]; then
      JQ_MISSING_WARNED=true
      log "warning: $config_path exists but jq is not installed; defaults.binaries.* overrides are ignored"
    fi
    return 0
  fi
  local configured
  configured=$(jq -r --arg k "$key" '.defaults.binaries[$k] // empty' \
    "$config_path" 2>/dev/null) || true
  configured="${configured#"${configured%%[![:space:]]*}"}"
  configured="${configured%"${configured##*[![:space:]]}"}"
  [[ -n "$configured" && "$configured" != "null" ]] && echo "$configured"
}

# Dev-build crow CLI next to a checked-out crow repo (Swift findCrowBinary's
# sibling check covers the running CrowApp; setup.sh runs outside the app).
find_dev_crow_binary() {
  local candidate ws_dir repo_dir
  if [[ -n "$DEV_ROOT" ]]; then
    for ws_dir in "$DEV_ROOT"/*/; do
      [[ -d "$ws_dir" ]] || continue
      repo_dir="${ws_dir}crow"
      [[ -d "$repo_dir/.git" ]] || continue
      for candidate in "$repo_dir/.build/debug/crow" "$repo_dir/.build/release/crow"; do
        [[ -x "$candidate" ]] && { echo "$candidate"; return 0; }
      done
    done
  fi
  for candidate in \
    "$HOME/Projects/crow/.build/debug/crow" \
    "$HOME/Projects/crow/.build/release/crow"; do
    [[ -x "$candidate" ]] && { echo "$candidate"; return 0; }
  done
  return 1
}

# Resolve the crow CLI used for all IPC in this script. Sets CROW_BIN.
# Order mirrors ClaudeHookConfigWriter.findCrowBinary() + config/symlink farm:
#   1. defaults.binaries.crow
#   2. {devRoot}/.claude/bin/crow symlink (CROW-487)
#   3. login-shell PATH
#   4. dev-build siblings under workspace clones / ~/Projects/crow
#   5. known install locations
#   6. inherited PATH (command -v)
resolve_crow_binary() {
  local configured p dev_path
  configured=$(binary_from_config "crow")
  if [[ -n "$configured" && -x "$configured" ]]; then
    CROW_BIN="$configured"
    return 0
  fi
  if [[ -n "$DEV_ROOT" ]]; then
    p="$DEV_ROOT/.claude/bin/crow"
    if [[ -x "$p" ]]; then
      CROW_BIN="$p"
      return 0
    fi
  fi
  resolve_login_path
  if [[ -n "$LOGIN_PATH" ]]; then
    p=$(find_on_path "crow" "$LOGIN_PATH") || true
    if [[ -n "$p" ]]; then
      CROW_BIN="$p"
      return 0
    fi
  fi
  dev_path=$(find_dev_crow_binary) || true
  if [[ -n "$dev_path" ]]; then
    CROW_BIN="$dev_path"
    return 0
  fi
  for p in \
    "$HOME/.local/bin/crow" \
    "/usr/local/bin/crow" \
    "/opt/homebrew/bin/crow"; do
    if [[ -x "$p" ]]; then
      CROW_BIN="$p"
      return 0
    fi
  done
  p=$(command -v crow 2>/dev/null) || true
  if [[ -n "$p" ]]; then
    CROW_BIN="$p"
    return 0
  fi
  return 1
}

# Search a list of candidate paths and PATH for the first executable matching
# $token (or full path). Echoes the resolved path, or empty on failure.
# Usage: resolve_binary <path_token> <config_key> <candidate1> [candidate2 ...]
#
# Discovery order mirrors CodingAgent.findBinary() (CROW-484):
#   1. defaults.binaries.<config_key>
#   2. {devRoot}/.claude/bin/<path_token> symlink farm (CROW-487)
#   3. login-shell PATH walk
#   4. explicit fallback candidate paths
#   5. inherited PATH (command -v)
resolve_binary() {
  local token="$1" config_key="$2"; shift 2
  local configured p bin_link
  configured=$(binary_from_config "$config_key")
  if [[ -n "$configured" && -x "$configured" ]]; then
    echo "$configured"
    return 0
  fi
  if [[ -n "$DEV_ROOT" ]]; then
    bin_link="$DEV_ROOT/.claude/bin/$token"
    if [[ -x "$bin_link" ]]; then
      echo "$bin_link"
      return 0
    fi
  fi
  resolve_login_path
  if [[ -n "$LOGIN_PATH" ]]; then
    p=$(find_on_path "$token" "$LOGIN_PATH") || true
    if [[ -n "$p" ]]; then
      echo "$p"
      return 0
    fi
  fi
  for p in "$@"; do
    [[ -n "$p" && -x "$p" ]] && { echo "$p"; return 0; }
  done
  p=$(command -v "$token" 2>/dev/null) || true
  [[ -n "$p" ]] && { echo "$p"; return 0; }
  return 1
}

# ─── Preflight ───────────────────────────────────────────────────────────────

preflight() {
  if ! resolve_crow_binary; then
    die "preflight" "crow binary not found; set defaults.binaries.crow in {devRoot}/.claude/config.json or add crow to your shell PATH"
  fi
  log "Resolved crow binary: $CROW_BIN"
  if ! command -v git >/dev/null 2>&1; then
    die "preflight" "git binary not found in PATH"
  fi
}

# Whether `key` is true in the JSON object `object` of a `crow` answer on stdin:
# true, false, or nothing when the answer doesn't say.
json_flag_in() { # json_flag_in <object> <key>
  tr -d '\n' | sed 's/[[:space:]]*:[[:space:]]*/:/g' | grep -oE "\"$1\":\{[^}]*\}" | head -1 \
    | grep -oE "\"$2\":(true|false)" | head -1 | cut -d: -f2
}

# Refuse an Antigravity start that can't work while there is nothing to clean up
# (crow#2044), as `crow start-work` does. This script has no terminal launch for
# it, and Crow has no gateway route for it. Without this, new-session or
# launch_agent refuses it once the worktree is there, and launch_agent once the
# session is there too and the ticket has moved. The answers are crowd's. One it
# doesn't give (an older crowd) refuses nothing here: those two steps still do.
check_antigravity() {
  [[ "$SKIP_LAUNCH" != "true" ]] || return 0
  local kind="$AGENT_KIND"
  if [[ -n "$SESSION_ID" ]]; then
    resolve_session_runtime || return 0
    [[ "$SESSION_RUNTIME" != "sdk" ]] || kind="$SESSION_AGENT_KIND"
  fi
  [[ -n "$kind" ]] || kind=$(read_agent_kind_from_config "work")
  [[ "$kind" == "antigravity" ]] || return 0

  local answer
  if answer=$("$CROW_BIN" gateway get --workspace "$WORKSPACE" 2>/dev/null) \
      && grep -qE '"gateway_set"[[:space:]]*:[[:space:]]*true' <<< "$answer"; then
    die "check_antigravity" "Workspace $WORKSPACE sends agents through a gateway, and Crow can't send Antigravity through one yet. Use another agent, or a workspace without a gateway."
  fi
  if [[ -n "$SESSION_ID" ]]; then
    [[ "$SESSION_RUNTIME" == "sdk" ]] || die "check_antigravity" "$ANTIGRAVITY_NEEDS_SDK"
    return 0
  fi

  # An explicit --runtime sdk needs the SDK runtime on. Without one it must also be the default for work sessions.
  answer=$("$CROW_BIN" agents list 2>/dev/null) || answer=""
  answer=$(tr -d '\n' <<< "$answer" | sed 's/[[:space:]]*:[[:space:]]*/:/g')
  if [[ "$answer" == *'"sdk_runtime":{'* ]]; then
    answer="${answer#*\"sdk_runtime\":}"
    [[ "$answer" != *'"enabled":false'* ]] || die "check_antigravity" "$ANTIGRAVITY_SDK_OFF"
    if [[ -z "$RUNTIME" ]] && grep -oE '"effective":\{[^}]*\}' <<< "$answer" | grep -q '"work":"terminal"'; then
      die "check_antigravity" "$ANTIGRAVITY_NEEDS_SDK"
    fi
  fi
  if [[ "$("$CROW_BIN" agents runtime-status 2>/dev/null | json_flag_in harnesses antigravity)" == "false" ]]; then
    die "check_antigravity" "This host can't start Antigravity on the SDK runtime. crow agents runtime-status says why."
  fi
}

# ─── Git Worktree ────────────────────────────────────────────────────────────

# Resolve BASE_BRANCH: explicit --base-branch flag wins, otherwise probe
# origin/HEAD locally (set by `git clone` for most repos), otherwise ask the
# remote, otherwise warn loudly and fall back to "main".
resolve_base_branch() {
  if [[ -n "$BASE_BRANCH" ]]; then
    log "Using base branch from --base-branch: $BASE_BRANCH"
    return
  fi
  local detected
  detected=$(git -C "$REPO_PATH" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || true
  detected="${detected#origin/}"
  if [[ -z "$detected" ]]; then
    detected=$(git -C "$REPO_PATH" ls-remote --symref origin HEAD 2>/dev/null \
      | awk '/^ref:/ { sub("refs/heads/", "", $2); print $2; exit }') || true
  fi
  if [[ -n "$detected" ]]; then
    BASE_BRANCH="$detected"
    log "Auto-detected base branch from origin/HEAD: $BASE_BRANCH"
  else
    BASE_BRANCH="main"
    log "WARNING: could not detect default branch for $REPO_PATH; falling back to 'main'"
  fi
}

# Print PATH with symlinks resolved in its longest existing prefix and `.`/`..`
# collapsed in the not-yet-existing tail. Mirrors WorktreePathPolicy.resolve in
# Packages/CrowCore so setup.sh and the daemon agree on what a path means.
resolve_physical_path() {
  local existing="$1" base comp
  local tail=() parts=()
  while [[ "$existing" == */ && "$existing" != "/" ]]; do existing="${existing%/}"; done
  while [[ -n "$existing" && "$existing" != "/" && ! -e "$existing" ]]; do
    tail=("${existing##*/}" ${tail[@]+"${tail[@]}"})
    # A relative path has no '/' left to strip; stop rather than spin.
    if [[ "$existing" == */* ]]; then existing="${existing%/*}"; else existing=""; fi
    while [[ "$existing" == */ && "$existing" != "/" ]]; do existing="${existing%/}"; done
  done
  [[ -z "$existing" ]] && existing="/"
  base=$(cd -P "$existing" 2>/dev/null && pwd -P) || base="$existing"
  local IFS='/'
  for comp in $base; do [[ -n "$comp" ]] && parts+=("$comp"); done
  for comp in ${tail[@]+"${tail[@]}"}; do
    case "$comp" in
      ""|.) ;;
      ..) [[ ${#parts[@]} -gt 0 ]] && unset "parts[$(( ${#parts[@]} - 1 ))]" ;;
      *) parts+=("$comp") ;;
    esac
    parts=(${parts[@]+"${parts[@]}"})
  done
  printf '/%s' "${parts[*]-}"
  echo
}

lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Collapse `.`, `..` and empty components without touching the filesystem.
# Mirrors WorktreePathPolicy.collapse: the spelled path is what Crow stores and
# later reads the workspace from, so it must name the same folder as the
# resolved one.
collapse_path() {
  local comp parts=()
  local IFS='/'
  for comp in $1; do
    case "$comp" in
      ""|.) ;;
      ..) [[ ${#parts[@]} -gt 0 ]] && unset "parts[$(( ${#parts[@]} - 1 ))]" ;;
      *) parts+=("$comp") ;;
    esac
    parts=(${parts[@]+"${parts[@]}"})
  done
  printf '/%s\n' "${parts[*]-}"
}

# Refuse a --worktree-path outside {devRoot}/{workspace}/{dir} (CROW-1396),
# BEFORE `git worktree add` creates anything. The workspace is derived from the
# path alone, so a worktree elsewhere silently loses its gateway, custom
# instructions and session-log upload. The daemon's `add-worktree` enforces the
# same rule (WorktreePathPolicy); this check exists so a bad path fails before
# the checkout is on disk rather than after. The folder must also be the
# --workspace this run resolves gateway / session-env / task provider for.
validate_worktree_path() {
  local config_path="$DEV_ROOT/.claude/config.json"
  local names=()
  if [[ -f "$config_path" ]]; then
    if ! command -v jq >/dev/null 2>&1; then
      log "WARNING: jq not found; skipping the local worktree-path check (crow add-worktree still enforces it)"
      return 0
    fi
    local name
    while IFS= read -r name; do
      [[ -n "$name" ]] && names+=("$name")
    done < <(jq -r '.workspaces[]?.name // empty' "$config_path" 2>/dev/null)
  fi

  local root full reason="" folder="" rel matched=""
  root=$(resolve_physical_path "$DEV_ROOT")
  full=$(resolve_physical_path "$WORKTREE_PATH")
  if [[ "$WORKTREE_PATH" != /* ]]; then
    reason="it is not an absolute path"
  elif [[ "$full" == "$root" ]]; then
    reason="it is the dev root itself"
  elif [[ "$full" != "$root"/* ]]; then
    reason="it is outside the dev root"
  else
    rel="${full#"$root"/}"
    folder="${rel%%/*}"
    local depth
    depth=$(printf '%s' "$rel" | tr -cd '/' | wc -c | tr -d ' ')
    if [[ "$(lowercase "$folder")" == "crow-reviews" ]]; then
      matched="crow-reviews"
    else
      local n
      for n in ${names[@]+"${names[@]}"}; do
        if [[ "$(lowercase "$n")" == "$(lowercase "$folder")" ]]; then matched="$n"; break; fi
      done
    fi
    if [[ -z "$matched" ]]; then
      if [[ "$depth" -eq 0 ]]; then
        reason="it sits directly in the dev root, not inside a workspace folder"
      else
        reason="'$folder' is not a configured workspace"
      fi
    elif [[ "$depth" -eq 0 ]]; then
      reason="it is the '$folder' folder itself, not a folder inside it"
    elif [[ "$depth" -gt 1 ]]; then
      local extra=$((depth - 1)) plural="s"
      [[ "$extra" -eq 1 ]] && plural=""
      reason="it is nested $extra level$plural too deep inside '$folder'"
    else
      # The spelled path must name the same folder (PR #1398 review): a
      # `{devRoot}/alias/x` with `alias` -> `Corveil` lands in Corveil but would
      # be attributed to `alias`.
      local spelled_root spelled spelled_folder=""
      spelled_root=$(collapse_path "$DEV_ROOT")
      spelled=$(collapse_path "$WORKTREE_PATH")
      if [[ "$spelled" != "$spelled_root"/* ]]; then
        reason="it does not spell out the dev root $spelled_root (it reaches it only through a symlink)"
      else
        spelled_folder="${spelled#"$spelled_root"/}"
        spelled_folder="${spelled_folder%%/*}"
        if [[ "$(lowercase "$spelled_folder")" != "$(lowercase "$folder")" ]]; then
          reason="'$spelled_folder' is a symlink to '$folder'; use '$folder' itself so Crow attributes the worktree to that workspace"
        fi
      fi
    fi
    if [[ -n "$reason" ]]; then
      :
    elif [[ "$matched" != "crow-reviews" && "$(lowercase "$matched")" != "$(lowercase "$WORKSPACE")" ]]; then
      reason="it is inside workspace '$matched', but --workspace is '$WORKSPACE'"
    fi
  fi
  [[ -z "$reason" ]] && return 0

  local configured="(none configured)"
  if [[ ${#names[@]} -gt 0 ]]; then
    configured=$(IFS=,; printf '%s' "${names[*]}" | sed 's/,/, /g')
  fi
  local display_root="${DEV_ROOT%/}"
  die "validate_worktree_path" "Worktree path '$WORKTREE_PATH' is not allowed: $reason. Expected $display_root/{workspace}/{dir} (one folder directly inside a configured workspace) or $display_root/crow-reviews/{dir}. Configured workspaces: $configured. Fix: create the worktree under one of those workspaces, or add its folder as a workspace with \`crow workspace add --name <folder>\`."
}

# Remove credentials from the URLs in a tool's output: everything between
# `://` and the last `@` of that word, and an http(s) URL's query. Greedy on
# purpose, since a raw password can itself hold `/` or `@`.
scrub_url_credentials() {
  LC_ALL=C sed -E \
    -e "s#://[^[:space:]'\"]*@#://#g" \
    -e "s#(https?://[^[:space:]'\"?]*)\?[^[:space:]'\"]*#\1#g"
}

# `git fetch origin` in $REPO_PATH, one at a time per clone (crow#1934). When a
# remote ref has moved, concurrent fetches in one clone race to update it and
# the losers exit 1 with "cannot lock ref". The lock file sits in the git common
# dir, so linked worktrees share it and other clones don't.
#
# macOS has no flock(1), so perl takes the flock(2). The kernel drops it when
# perl exits, however it exits, so a setup that dies leaves no stale lock. git
# doesn't inherit the descriptor (perl opens it close-on-exec), so a background
# `git maintenance` or ssh master can't keep it. The wait is bounded: past
# FETCH_LOCK_WAIT, or with no usable perl or lock file, the fetch just runs,
# and setup_worktree's retry covers a lost race.
fetch_origin() {
  local fetch=(git -C "$REPO_PATH" fetch --quiet origin)
  local common_dir=""
  common_dir=$(cd "$REPO_PATH" 2>/dev/null \
    && dir=$(git rev-parse --git-common-dir 2>/dev/null) \
    && cd "$dir" 2>/dev/null && pwd -P) || common_dir=""
  if [[ -z "$common_dir" ]] || ! perl -MFcntl=:flock -MErrno -e 1 >/dev/null 2>&1; then
    "${fetch[@]}"
    return
  fi
  # shellcheck disable=SC2016  # perl's variables, not the shell's
  perl -MFcntl=:flock -MErrno -e '
    my ($path, $wait) = splice(@ARGV, 0, 2);
    my $lock;
    if (open($lock, ">>", $path)) {
      my $deadline = time + $wait;
      until (flock($lock, LOCK_EX | LOCK_NB)) {
        last unless $!{EWOULDBLOCK} || $!{EINTR};
        if (time >= $deadline) {
          print STDERR "another fetch held $path for ${wait}s; fetching anyway\n";
          last;
        }
        select(undef, undef, undef, 0.1);
      }
    }
    my $status = system { $ARGV[0] } @ARGV;
    exit($status == -1 ? 127 : $status & 127 ? 128 + ($status & 127) : $status >> 8);
  ' "$common_dir/crow-fetch.lock" "$FETCH_LOCK_WAIT" "${fetch[@]}"
}

# Fetch origin, retrying a failure once: a fetch outside setup.sh (an agent's,
# the operator's) doesn't take our lock. A second failure ends the run with the
# tail of git's own error.
fetch_origin_or_die() {
  local output attempt
  for attempt in 1 2; do
    if output=$(fetch_origin 2>&1); then
      [[ -z "$output" ]] || scrub_url_credentials <<< "$output" >&2
      return 0
    fi
    output=$(scrub_url_credentials <<< "$output")
    log "git fetch origin failed (attempt $attempt of 2): $output"
    if [[ "$attempt" == 1 ]]; then
      RETRIES="${RETRIES:+$RETRIES, }\"git-fetch\""
      sleep "$FETCH_RETRY_DELAY"
    fi
  done
  if [[ ${#output} -gt 400 ]]; then output="...${output: -400}"; fi
  die "git_fetch" "git fetch origin failed: ${output:-git printed no error}"
}

# --fetch-only: one try, no retry. `crow start-work` runs this while it reads the
# ticket; when it fails, the setup that follows fetches again, with its retry.
fetch_only() {
  local output
  if ! output=$(fetch_origin 2>&1); then
    output=$(scrub_url_credentials <<< "$output")
    die "git_fetch" "git fetch origin failed: ${output:-git printed no error}"
  fi
  printf '{"status":"ok"}\n'
}

# True when $REPO_PATH has origin's branch $1.
has_origin_branch() {
  git -C "$REPO_PATH" show-ref --verify --quiet "refs/remotes/origin/$1"
}

# True when origin has $BRANCH. Asks origin only when the clone can't tell:
# after a fetch of every head, a branch the clone doesn't have isn't there. One
# it does have may since have been deleted (a fetch doesn't prune), and a clone
# that fetches only some branches knows nothing about the others.
branch_on_origin() {
  local refspecs
  if ! has_origin_branch "$BRANCH"; then
    refspecs=$(git -C "$REPO_PATH" config --get-all remote.origin.fetch 2>/dev/null) || refspecs=""
    if grep -qxF '+refs/heads/*:refs/remotes/origin/*' <<< "$refspecs" && ! grep -q '^\^' <<< "$refspecs"; then
      return 1
    fi
  fi
  [[ -n "$(git -C "$REPO_PATH" ls-remote --heads origin "$BRANCH" 2>/dev/null)" ]]
}

setup_worktree() {
  if [[ "$ORIGIN_FETCHED" == true ]]; then
    log "Origin was just fetched by the caller"
  else
    log "Fetching origin..."
    fetch_origin_or_die
  fi

  resolve_base_branch

  # The caller's fetch ran beside its search for the ticket's PR, so a branch
  # pushed in between can be missing.
  if [[ "$ORIGIN_FETCHED" == true ]] && ! has_origin_branch "${PR_BRANCH:-$BASE_BRANCH}"; then
    log "origin/${PR_BRANCH:-$BASE_BRANCH} is missing; fetching origin again..."
    fetch_origin_or_die
  fi

  # Determine which branch and tracking mode to use
  local use_branch="$BRANCH"
  local track_flag="--no-track"
  local base_ref="origin/$BASE_BRANCH"

  if [[ -n "$PR_BRANCH" ]]; then
    # PR branch: track the remote PR branch
    use_branch="$PR_BRANCH"
    track_flag="--track"
    base_ref="origin/$PR_BRANCH"
    log "Using PR branch: $PR_BRANCH"
  else
    # Check if branch already exists on remote
    if branch_on_origin; then
      track_flag="--track"
      base_ref="origin/$BRANCH"
      log "Branch $BRANCH exists on remote, will track"
    else
      log "Creating new branch $BRANCH from origin/$BASE_BRANCH"
    fi
  fi

  log "Creating worktree at $WORKTREE_PATH..."
  local wt_err
  if ! wt_err=$(git -C "$REPO_PATH" worktree add "$WORKTREE_PATH" \
       -b "$use_branch" \
       $track_flag \
       "$base_ref" 2>&1); then
    # Branch or worktree might already exist — clean up and retry
    log "Worktree add failed, attempting cleanup..."
    log "  Error was: $wt_err"
    # Remove any existing worktree at this path first
    git -C "$REPO_PATH" worktree remove "$WORKTREE_PATH" --force 2>/dev/null || true
    # Prune stale worktree references
    git -C "$REPO_PATH" worktree prune 2>/dev/null || true
    # Now delete the branch (safe after worktree removal)
    git -C "$REPO_PATH" branch -D "$use_branch" 2>/dev/null || true

    log "Retrying worktree creation..."
    if ! wt_err=$(git -C "$REPO_PATH" worktree add "$WORKTREE_PATH" \
         -b "$use_branch" \
         $track_flag \
         "$base_ref" 2>&1); then
      die "git_worktree_add" "Failed to create worktree at $WORKTREE_PATH: $wt_err"
    fi
  fi

  log "Worktree created successfully"
}

# ─── Crow Session ────────────────────────────────────────────────────────────

# The form link URLs are compared in: no fragment, query or trailing slash,
# no PR tab (`/files`, `/changes`, `/commits/<sha>`, …), and lowercase, since
# GitHub owners and repos ignore case. For comparing only: links keep the URL given.
link_url_key() {
  local url="${1%%#*}"
  local pull='^(.*/pull/[0-9]+)/(files|changes|commits|checks|conflicts)(/[^/]+)?$'
  url="${url%%\?*}"
  while [[ "$url" == */ ]]; do url="${url%/}"; done
  if [[ "$url" =~ $pull ]]; then url="${BASH_REMATCH[1]}"; fi
  printf '%s' "$url" | tr '[:upper:]' '[:lower:]'
}

# A fresh UUID, or nothing when this host can't make one.
new_request_key() {
  uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid 2>/dev/null || true
}

# Ask crowd about this run's request key until it answers, for up to CROWD_WAIT
# seconds (a check already under way finishes first). Prints its answer.
# 0: crowd knows request keys, so sending new-session again is safe.
# 75: crowd never answered. Anything else: it answered but doesn't know request
# keys (an older crowd), and would create a second session.
find_by_request_key() {
  local key="$1" deadline=$((SECONDS + CROWD_WAIT)) status
  while true; do
    status=0
    "$CROW_BIN" find-session --request-key "$key" 2>/dev/null || status=$?
    [[ "$status" -eq 75 && $SECONDS -lt $deadline ]] || return "$status"
    sleep "$CROWD_POLL"
  done
}

create_session() {
  # Step 1: Create session (or use existing)
  if [[ -z "$SESSION_ID" ]]; then
    log "Creating session: $SESSION_NAME"
    local result
    local ns_args=("$CROW_BIN" new-session --name "$SESSION_NAME")
    [[ "$EXPLORE" == "true" ]] && ns_args+=(--explore)
    [[ "$CASCADE" == "true" ]] && ns_args+=(--cascade)
    # The runtime and the agent (#1622). crowd resolves the session's runtime
    # from these: an explicit --runtime wins, else the configured default,
    # which only applies to an agent the SDK runs (Claude Code, and Codex,
    # OpenCode, Grok Build and Antigravity where this host can start them), so it
    # must see the real harness.
    if [[ "$RUNTIME" == "sdk" ]]; then
      ns_args+=(--runtime sdk --agent "${SDK_AGENT_KIND:-claude-code}")
    else
      [[ -n "$RUNTIME" ]] && ns_args+=(--runtime "$RUNTIME")
      [[ -n "$AGENT_KIND" ]] && ns_args+=(--agent "$AGENT_KIND")
    fi
    [[ -n "$MODEL" ]] && ns_args+=(--model "$MODEL")
    [[ -n "$EFFORT" ]] && ns_args+=(--effort "$EFFORT")
    [[ -n "$PERMISSION_MODE" ]] && ns_args+=(--permission-mode "$PERMISSION_MODE")
    # crowd may create the session and its reply still get lost (crow#1935).
    # The key is this run's own: sent again, it returns the session the first
    # request created, or creates it if that one never arrived.
    local request_key status=0
    local keyed_args=("${ns_args[@]}")
    request_key=$(new_request_key)
    [[ -n "$request_key" ]] && keyed_args+=(--request-key "$request_key")
    result=$("${keyed_args[@]}" 2>&1) || status=$?
    # A crow CLI from before the key refuses the flag without asking crowd
    # anything: create the session as that CLI always has, with no retry.
    if [[ "$status" -ne 0 && "$result" == *"Unknown option '--request-key'"* ]]; then
      log "This crow CLI has no --request-key; creating the session without one"
      status=0
      result=$("${ns_args[@]}" 2>&1) || status=$?
      request_key=""
    fi
    # 75: crowd didn't answer. Any other failure is a refusal, and stays one.
    if [[ "$status" -eq 75 && -n "$request_key" ]]; then
      log "crowd didn't answer new-session; checking whether it can be sent again: $result"
      local find_status=0
      find_by_request_key "$request_key" >/dev/null || find_status=$?
      if [[ "$find_status" -eq 0 ]]; then
        RETRIES="${RETRIES:+$RETRIES, }\"new-session-reply-lost\""
        status=0
        result=$("${keyed_args[@]}" 2>&1) || status=$?
      elif [[ "$find_status" -ne 75 ]]; then
        die "new_session" "crow new-session got no answer: $result. It wasn't sent again, because this crowd is older than request keys and could create a second session. Look for '$SESSION_NAME' in crow list-sessions before creating another."
      fi
      if [[ "$status" -eq 75 ]]; then
        # One look, so the error names the session when crowd can say.
        CROWD_WAIT=0
        SESSION_ID=$(find_by_request_key "$request_key" | json_val "session_id") || true
        die "new_session" "crow new-session got no answer: $result. The session may exist: once crowd answers, 'crow find-session --request-key $request_key' says whether it does. Pass its session_id as --session-id."
      fi
    fi
    if [[ "$status" -ne 0 ]]; then
      die "new_session" "crow new-session failed: $result"
    fi
    SESSION_ID=$(json_val "session_id" <<< "$result")
    if [[ -z "$SESSION_ID" ]]; then
      die "new_session" "Could not parse session_id from: $result"
    fi
    # An older crowd reports no runtime: its sessions all run in a terminal.
    SESSION_RUNTIME=$(json_val "agent_runtime" <<< "$result")
    [[ -n "$SESSION_RUNTIME" ]] || SESSION_RUNTIME="terminal"
    SESSION_AGENT_KIND=$(json_val "agent_kind" <<< "$result")
    log "Session created: $SESSION_ID (runtime: $SESSION_RUNTIME)"
  else
    log "Using existing session: $SESSION_ID"
  fi

  # Step 2: Set ticket metadata (if URL provided). The number is optional —
  # Jira keys (e.g. MAXX-6846) have no standalone numeric id, so gate on the
  # URL and add --number only when it's actually numeric. (crow set-ticket
  # accepts --url/--title without --number; a non-numeric --number would make
  # ArgumentParser reject the whole call and drop url+title too.)
  if [[ -n "$TICKET_URL" ]]; then
    log "Setting ticket metadata..."
    local ticket_args=("$CROW_BIN" set-ticket --session "$SESSION_ID" --url "$TICKET_URL")
    [[ -n "$TICKET_TITLE" ]] && ticket_args+=(--title "$TICKET_TITLE")
    [[ "$TICKET_NUMBER" =~ ^[0-9]+$ ]] && ticket_args+=(--number "$TICKET_NUMBER")
    # Ticket metadata is required for a ticketed workspace (#1166). set-ticket
    # overwrites; a failure is not "already set". Swallowing it left sessions
    # with a cosmetic add-link ticket row but null ticket_url, which blocks
    # mark-in-review / can_set_project_status.
    local ticket_result
    if ! ticket_result=$("${ticket_args[@]}" 2>&1); then
      die "set_ticket" "crow set-ticket failed: $ticket_result"
    fi
  fi

  # Step 3: Register worktree. The first worktree of a session is primary
  # even when the caller omitted --primary (CROW-1218) — PR auto-link and
  # launch both key off that row. Secondary repos attach to a session that
  # already has one, so they stay non-primary unless --primary was passed.
  if [[ "$PRIMARY" != "true" ]] && ! session_has_registered_worktree; then
    PRIMARY=true
    log "Marking first worktree as primary"
  fi
  log "Registering worktree..."
  local wt_args=("$CROW_BIN" add-worktree --session "$SESSION_ID"
    --repo "$REPO"
    --repo-path "$REPO_PATH"
    --path "$WORKTREE_PATH"
    --branch "$BRANCH")
  [[ "$PRIMARY" == "true" ]] && wt_args+=(--primary)
  local wt_result
  if ! wt_result=$("${wt_args[@]}" 2>&1); then
    die "add_worktree" "crow add-worktree failed: $wt_result"
  fi
  # CROW-1785: the daemon warns when the repo tracks .claude/settings.local.json
  # (Crow hides its own writes there from git, but the repo should stop
  # tracking it). Pass that on so the Manager can tell the operator.
  if command -v jq >/dev/null 2>&1; then
    local wt_warning
    wt_warning=$(jq -r '.warning // empty' <<< "$wt_result" 2>/dev/null) || wt_warning=""
    if [[ -n "$wt_warning" ]]; then
      log "WARNING: $wt_warning"
    fi
  fi

  # Step 4: Add the PR link (if a PR was detected), before the ticket link.
  # `add-link` skips a URL the session already links, so with the ticket first
  # a session started on a PR URL (--ticket-url and --pr-url the same) ended
  # with only a `ticket` row, and no PR automation watched it (crow#1823).
  if [[ -n "$PR_URL" && -n "$PR_NUMBER" ]]; then
    log "Adding PR link..."
    "$CROW_BIN" add-link --session "$SESSION_ID" \
      --label "PR #$PR_NUMBER" \
      --url "$PR_URL" \
      --type pr >/dev/null 2>&1 \
      || log "Warning: add-link (PR) failed"
  fi

  # Step 4a: Add ticket link (if URL provided), unless it is the PR's own URL
  # (compared by link_url_key, so `/files` or a `#comment` doesn't count),
  # which step 4 already linked as the PR. GitHub/GitLab chips read
  # `Issue #N`; Jira (non-numeric) stays `Issue` (CROW-1167).
  if [[ -n "$TICKET_URL" && "$(link_url_key "$TICKET_URL")" != "$(link_url_key "$PR_URL")" ]]; then
    log "Adding ticket link..."
    local ticket_label="Issue"
    [[ "$TICKET_NUMBER" =~ ^[0-9]+$ ]] && ticket_label="Issue #$TICKET_NUMBER"
    "$CROW_BIN" add-link --session "$SESSION_ID" \
      --label "$ticket_label" \
      --url "$TICKET_URL" \
      --type ticket >/dev/null 2>&1 \
      || log "Warning: add-link (ticket) failed"
  fi
}

# ─── Per-Worktree Settings (attribution trailer) ─────────────────────────────

# What a cascade session may run without a prompt, as a JSON array: what the
# crow-cascade-epic skill runs in a cascade that goes well. Everything else asks:
# posting a comment, editing a PR, `crow send`, deleting anything, and the `crow`
# verbs that can print a gateway key. `gh api repos/*` and `glab api` can write as
# well as read, which is one reason a cascade reads only trusted people's comments.
#
# The files it writes are in {devRoot}/crow-cascades/, not in .claude: Claude Code
# asks about each write under .claude, whatever these rules say.
#
# A rule names each GitLab host the configured workspaces use. A `*` in its place
# would do nothing beside the trailing `:*`, and without that would match any text,
# other programs included.
cascade_gitlab_hosts() {
  local config_path="$DEV_ROOT/.claude/config.json" hosts=""
  if [[ -f "$config_path" ]]; then
    hosts=$(jq -c '[.workspaces[]? | select(.provider == "gitlab" or .taskProvider == "gitlab")
      | (.host // "") | sub("^https?://"; "") | sub("/.*$"; "") | if . == "" then "gitlab.com" else . end
      | (., ascii_downcase) | select(test("^[A-Za-z0-9.-]+(:[0-9]+)?$"))] | unique' "$config_path" 2>/dev/null) || hosts=""
  fi
  printf '%s' "${hosts:-[]}"
}

cascade_allow_rules() {
  # `//` starts an absolute path in a file rule.
  jq -n --arg dev "$DEV_ROOT" --arg abs "/$DEV_ROOT" --argjson gitlab "$(cascade_gitlab_hosts)" '[
    "Bash(bash \($dev)/.claude/skills/crow-cascade-epic/cascade.sh *)",
    "Bash(bash \($dev)/.claude/skills/crow-workspace/setup.sh *)",
    "Bash(crow list-sessions:*)", "Bash(crow get-session:*)",
    "Bash(crow list-worktrees:*)", "Bash(crow add-worktree:*)",
    "Bash(crow list-terminals:*)", "Bash(crow set-autonomy:*)",
    "Bash(crow merge-gate:*)", "Bash(crow automation get:*)", "Bash(crow defaults get:*)",
    "Bash(crow workspace list:*)", "Bash(crow workspace get:*)", "Bash(crow workspace repos:*)",
    "Bash(gh issue view:*)", "Bash(gh pr view:*)", "Bash(gh pr list:*)", "Bash(gh repo view:*)",
    "Bash(gh api repos/*)", "Bash(gh api user --jq .login)",
    ($gitlab[] | "Bash(GITLAB_HOST=\(.) glab \("issue view", "mr view", "mr list", "repo view", "api"):*)"),
    "mcp__jira__jira_search", "mcp__jira__jira_get_issue",
    "Bash(sleep:*)",
    "Read(\($abs)/.claude/skills/**)", "Read(\($abs)/.claude/cascades/**)",
    "Read(\($abs)/crow-cascades/**)", "Edit(\($abs)/crow-cascades/**)"
  ]'
}

# Write a per-worktree .claude/settings.local.json that overrides Claude Code's
# attribution.commit so commits include a `Crow-Session: <uuid>` trailer
# alongside the standard `Co-Authored-By: Claude` line, and — when this workspace
# has an AI gateway (CROW-402) — an `env` block so manual `claude` re-runs in the
# terminal inherit the gateway. Always bakes `CROW_SESSION_ID` into that env
# block when SESSION_ID is set (CROW-1220). Runs for every worktree (primary and
# secondary) regardless of --skip-launch, so any worktree the user later opens
# with Claude Code picks up both overrides.
write_settings_local() {
  # Resolve the gateway and session env first so their blocks are written even
  # when attribution trailers are disabled.
  resolve_gateway_env
  resolve_session_env

  local want_attribution=false
  if is_attribution_trailers_enabled && [[ -n "$SESSION_ID" ]]; then
    want_attribution=true
  elif [[ -z "$SESSION_ID" ]]; then
    log "Warning: SESSION_ID not set, skipping attribution trailer"
  else
    log "Attribution trailers disabled via config"
  fi

  if [[ "$want_attribution" != true && "$WS_HAS_GATEWAY" != true && -z "$WS_SESSION_ENV" && -z "$SESSION_ID" ]]; then
    log "No attribution trailer, gateway, session env, or CROW_SESSION_ID to write; skipping settings.local.json"
    return
  fi

  if ! command -v jq >/dev/null 2>&1; then
    log "jq not found; skipping settings.local.json"
    return
  fi

  local settings_dir="$WORKTREE_PATH/.claude"
  local settings_path="$settings_dir/settings.local.json"
  mkdir -p "$settings_dir"

  # Resolve the agent display name so it lands in the JSON as a literal string.
  # Claude Code's settings.local.json is parsed as JSON, not by a shell, so any
  # ${VAR:-default} expression would survive verbatim and leak into commits
  # (#447). Fall back to read_agent_kind_from_config when --agent-kind wasn't
  # provided, matching launch_agent's resolution order.
  local resolved_kind="$AGENT_KIND"
  if [[ -z "$resolved_kind" ]]; then
    resolved_kind=$(read_agent_kind_from_config "work")
  fi
  local display_name
  display_name=$(agent_display_name "$resolved_kind")

  # Merge into existing settings (preserving hooks etc.) via jq, which handles
  # JSON escaping of the newlines in the commit trailer and the header values.
  local base="{}"
  [[ -f "$settings_path" ]] && base=$(cat "$settings_path")

  local commit_trailer="🐦‍⬛ Generated with $display_name, orchestrated by Crow

Co-Authored-By: Claude <noreply@anthropic.com>
Crow-Session: $SESSION_ID"

  # Build a JSON object from the resolved KEY=VALUE session-env pairs (CROW-543).
  # Values are baked via `jq --arg` so quotes/specials are safe; the iterative
  # .[$k]=$v overwrite makes flag pairs (emitted last by resolve_session_env)
  # win over a same-named config key.
  local session_env_json="{}" pair key value
  if [[ -n "$WS_SESSION_ENV" ]]; then
    while IFS= read -r pair; do
      [[ -n "$pair" ]] || continue
      key="${pair%%=*}"
      value="${pair#*=}"
      if ! session_env_json=$(jq --arg k "$key" --arg v "$value" '.[$k] = $v' <<< "$session_env_json"); then
        die "settings_local" "jq failed to build session env object"
      fi
    done <<< "$WS_SESSION_ENV"
  fi

  # CROW-1220: always bake the session id so the coder prompt's
  # `crow add-link --session "$CROW_SESSION_ID"` works even when the harness
  # sandbox does not inherit tmux extraEnv. Applied last so it cannot be
  # clobbered by a same-named sessionEnv key (same rule as gateway keys).
  if [[ -n "$SESSION_ID" ]]; then
    if ! session_env_json=$(jq --arg v "$SESSION_ID" '.CROW_SESSION_ID = $v' <<< "$session_env_json"); then
      die "settings_local" "jq failed to set CROW_SESSION_ID"
    fi
  fi

  # CROW-1484: the gateway env names the tool env script in CLAUDE_ENV_FILE so
  # Bash tool commands don't inherit ANTHROPIC_CUSTOM_HEADERS. Fail open: a
  # missing script is skipped by Claude Code, so the launch still works.
  if [[ "$WS_HAS_GATEWAY" == true ]] && ! ensure_tool_env_script; then
    log "Could not write $CROW_TOOL_ENV_SCRIPT; Bash tool commands will inherit ANTHROPIC_CUSTOM_HEADERS"
  fi

  local allow_rules="[]"
  if [[ "$CASCADE" == true ]]; then
    allow_rules=$(cascade_allow_rules) || die "settings_local" "jq failed to build the cascade's permission rules"
  fi

  local merged
  if ! merged=$(jq \
    --argjson allow "$allow_rules" \
    --argjson want_attr "$want_attribution" \
    --arg commit "$commit_trailer" \
    --argjson want_gw "$WS_HAS_GATEWAY" \
    --arg base_url "$WS_BASE_URL" \
    --arg headers "$WS_CUSTOM_HEADERS" \
    --arg tool_env "$CROW_TOOL_ENV_SCRIPT" \
    --argjson session_env "$session_env_json" \
    '(if $want_attr then .attribution.commit = $commit else . end)
     | (if ($session_env | length) > 0 then .env = (.env // {}) + $session_env else . end)
     | (if $want_gw then .env.ANTHROPIC_BASE_URL = $base_url
                       | .env.ANTHROPIC_CUSTOM_HEADERS = $headers
                       | .env.CLAUDE_ENV_FILE = $tool_env else . end)
     | (if ($allow | length) > 0
        then .permissions.allow = ((.permissions.allow // []) | . + ($allow - .)) else . end)' \
    <<< "$base"); then
    die "settings_local" "jq failed to build settings.local.json"
  fi
  printf '%s\n' "$merged" > "$settings_path"
  # The env block can carry a resolved bearer token, so restrict the file to
  # owner-only — matching ConfigStore's 0600 on config.json.
  chmod 600 "$settings_path" 2>/dev/null || true

  local wrote=""
  [[ "$want_attribution" == true ]] && wrote="attribution"
  [[ "$WS_HAS_GATEWAY" == true ]] && wrote="${wrote:+$wrote + }gateway env"
  [[ -n "$WS_SESSION_ENV" || -n "$SESSION_ID" ]] && wrote="${wrote:+$wrote + }session env"
  log "Wrote settings.local.json ($wrote) to $settings_path (agent: $display_name)"

  # Belt-and-suspenders: add the file to the per-worktree git exclude so it
  # is never accidentally committed even if the repo's .gitignore does not
  # already cover .claude/settings.local.json. For worktrees, this lives at
  # .git/worktrees/<name>/info/exclude — `git rev-parse --git-path` resolves it.
  local exclude_file
  exclude_file="$(git -C "$WORKTREE_PATH" rev-parse --git-path info/exclude 2>/dev/null)" || return 0
  [[ -n "$exclude_file" ]] || return 0
  mkdir -p "$(dirname "$exclude_file")"
  touch "$exclude_file"
  if ! grep -qxF '.claude/settings.local.json' "$exclude_file" 2>/dev/null; then
    printf '\n# Added by crow setup.sh\n.claude/settings.local.json\n' >> "$exclude_file"
  fi
}

# ─── Per-Worktree prepare-commit-msg Hook (CROW-518) ─────────────────────────

# Install a per-worktree `prepare-commit-msg` hook that idempotently appends
# `Crow-Session: <uuid>` and `Co-Authored-By: Claude` trailers to commit
# messages when missing. Closes the bypass where Claude Code's
# `attribution.commit` setting only fires for its own commit flow — hand-rolled
# `git commit -m`/heredoc commits skip it and produce trailerless commits, which
# defeats the `crow:merge` auto-merge gate (CROW-518).
#
# Worktree-scoped: enables `extensions.worktreeConfig` on the main repo
# (idempotent, one-time), sets per-worktree `core.hooksPath` to this worktree's
# gitdir hooks dir, and writes the session id to a `CROW_SESSION_ID` file under
# the same gitdir. Sibling worktrees of the same repo carry their own session
# id (or none) and are unaffected.
install_commit_hook() {
  if ! is_attribution_trailers_enabled; then
    log "Attribution trailers disabled via config; removing any prepare-commit-msg hook"
    remove_commit_hook
    return
  fi

  if [[ -z "$SESSION_ID" ]]; then
    log "Warning: SESSION_ID not set, skipping prepare-commit-msg hook"
    return
  fi

  if ! command -v git >/dev/null 2>&1; then
    log "git not found; skipping prepare-commit-msg hook"
    return
  fi

  local worktree_gitdir hooks_dir session_id_file
  worktree_gitdir=$(git -C "$WORKTREE_PATH" rev-parse --git-dir 2>/dev/null) || {
    log "Warning: could not resolve worktree gitdir; skipping hook install"
    return
  }
  # `git rev-parse --git-path hooks` resolves to $GIT_COMMON_DIR/hooks (shared
  # across worktrees by default), which would pollute every sibling worktree.
  # Compose the per-worktree path off --git-dir instead.
  hooks_dir="$worktree_gitdir/hooks"
  session_id_file=$(git -C "$WORKTREE_PATH" rev-parse --git-path CROW_SESSION_ID 2>/dev/null) || {
    log "Warning: could not resolve CROW_SESSION_ID path; skipping hook install"
    return
  }

  # Enable per-worktree config on the main repo (idempotent). Required before
  # `git config --worktree` writes to a per-worktree `config.worktree` file
  # instead of falling back to the shared local config.
  git -C "$WORKTREE_PATH" config --local extensions.worktreeConfig true \
    >/dev/null 2>&1 || log "Warning: failed to enable extensions.worktreeConfig"

  # Point this worktree at its own hooks dir using an absolute path so the
  # resolution does not depend on the agent's cwd at commit time.
  git -C "$WORKTREE_PATH" config --worktree core.hooksPath "$hooks_dir" \
    >/dev/null 2>&1 || log "Warning: failed to set per-worktree core.hooksPath"

  mkdir -p "$hooks_dir"
  printf '%s\n' "$SESSION_ID" > "$session_id_file"

  local hook_path="$hooks_dir/prepare-commit-msg"
  # The hook body is a verbatim heredoc — defined here so it lives in one
  # place. Resources/crow-workspace-setup.sh.template and crowd's
  # WorktreeSessionSettings.commitHookBody (crow#1823) carry byte-identical
  # copies; AttributionSkillTests and WorktreeSessionSettingsTests guard
  # against drift.
  cat > "$hook_path" <<'CROW_HOOK_EOF'
#!/bin/sh
# Crow prepare-commit-msg hook (CROW-518).
# Idempotently appends `Crow-Session: <uuid>` and `Co-Authored-By: Claude`
# trailers to commit messages when missing. Resolves the session id from a
# CROW_SESSION_ID file in this worktree's gitdir, so sibling worktrees that
# don't carry one are no-ops. Never blocks a commit.
set -u

COMMIT_MSG_FILE="${1:-}"
COMMIT_SOURCE="${2:-}"

[ -n "$COMMIT_MSG_FILE" ] && [ -f "$COMMIT_MSG_FILE" ] || exit 0

# Merge / squash messages get crafted server-side later — leave them alone.
case "$COMMIT_SOURCE" in
  merge|squash) exit 0 ;;
esac

SESSION_ID_FILE="$(git rev-parse --git-path CROW_SESSION_ID 2>/dev/null)" || exit 0
[ -f "$SESSION_ID_FILE" ] || exit 0
SESSION_ID="$(tr -d '[:space:]' < "$SESSION_ID_FILE" 2>/dev/null)"
[ -n "$SESSION_ID" ] || exit 0

# Skip when the message body has no non-comment content (`git commit -m ""`
# or a `# …` template-only file). Without this, an empty commit attempt
# would grow a body and the resulting "git commit -m ''" no-op-fails path
# would surface a confusing-looking message.
if ! grep -vE '^[[:space:]]*#' "$COMMIT_MSG_FILE" 2>/dev/null \
   | grep -q '[^[:space:]]'; then
  exit 0
fi

ADD_CROW=1
# Skip the Crow-Session trailer when ANY Crow-Session line already exists —
# preserves a user-typed trailer even if its UUID differs from ours; the
# crow:merge gate only needs at least one matching known session UUID.
if grep -qE '^Crow-Session:[[:space:]]' "$COMMIT_MSG_FILE" 2>/dev/null; then
  ADD_CROW=0
fi

ADD_COAUTH=1
if grep -qE '^Co-Authored-By:[[:space:]]*Claude' "$COMMIT_MSG_FILE" 2>/dev/null; then
  ADD_COAUTH=0
fi

if [ "$ADD_CROW" -eq 0 ] && [ "$ADD_COAUTH" -eq 0 ]; then
  exit 0
fi

# Apply remaining additions in a single interpret-trailers call so the
# resulting block is blank-line-separated from the body and line-anchored
# (matches IssueTracker.crowSessionTrailerPattern with .anchorsMatchLines).
if [ "$ADD_CROW" -eq 1 ] && [ "$ADD_COAUTH" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Crow-Session: $SESSION_ID" \
    --trailer "Co-Authored-By: Claude <noreply@anthropic.com>" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
elif [ "$ADD_CROW" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Crow-Session: $SESSION_ID" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
elif [ "$ADD_COAUTH" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Co-Authored-By: Claude <noreply@anthropic.com>" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
fi

exit 0
CROW_HOOK_EOF
  chmod +x "$hook_path" 2>/dev/null || true
  log "Installed prepare-commit-msg hook at $hook_path"
}

# Remove a previously installed prepare-commit-msg hook and its companion
# CROW_SESSION_ID file. Called when attributionTrailers flips to false so a
# stale install does not keep adding trailers. Leaves
# `extensions.worktreeConfig` and `core.hooksPath` alone — both are harmless
# when the hook file is gone.
remove_commit_hook() {
  if ! command -v git >/dev/null 2>&1; then
    return
  fi
  local worktree_gitdir hooks_dir session_id_file
  worktree_gitdir=$(git -C "$WORKTREE_PATH" rev-parse --git-dir 2>/dev/null) || return
  hooks_dir="$worktree_gitdir/hooks"
  session_id_file=$(git -C "$WORKTREE_PATH" rev-parse --git-path CROW_SESSION_ID 2>/dev/null) || return
  rm -f "$hooks_dir/prepare-commit-msg" "$session_id_file" 2>/dev/null || true
}

# ─── GitHub Housekeeping (best-effort) ───────────────────────────────────────

# Assign the ticket and move its board card, beside the agent's launch. The
# agent needs neither, and `gh` can be slow or stuck, so they don't hold it up.
#
# They run in their own process group with SIGHUP ignored, so they finish even
# when this script, or whoever ran it, is gone. Nothing of theirs keeps our
# stdout or stderr open: crowd reads both to the end. finish_housekeeping passes
# their log on. With no log to write, they run here, as they always did.
start_housekeeping() {
  if [[ -z "$TICKET_URL" || ( "$SKIP_ASSIGN" == "true" && "$SKIP_PROJECT_STATUS" == "true" ) ]]; then
    github_ops
    jira_ops
    return
  fi
  local dir="$DEV_ROOT/.claude/logs"
  local path="$dir/housekeeping-$SESSION_NAME-$$.log"
  if ! ( umask 077; mkdir -p "$dir" && : > "$path" ) 2>/dev/null; then
    log "Can't write $path; assigning the ticket before the launch"
    github_ops >&2
    jira_ops >&2
    return
  fi
  HOUSEKEEPING_LOG="$path"
  log "Assigning the ticket and moving its board card in the background..."
  set -m
  ( trap '' HUP; github_ops; jira_ops ) </dev/null >>"$HOUSEKEEPING_LOG" 2>&1 &
  HOUSEKEEPING_PID=$!
  set +m
}

# Once the agent has started, wait up to HOUSEKEEPING_WAIT seconds for
# start_housekeeping's work and pass on what it logged. Its warnings also go in
# the result: `crow start-work` shows the operator the result, not this log.
finish_housekeeping() {
  [[ -n "$HOUSEKEEPING_PID" ]] || return 0
  local deadline=$((SECONDS + HOUSEKEEPING_WAIT)) running=true line
  while true; do
    kill -0 "$HOUSEKEEPING_PID" 2>/dev/null || { running=false; break; }
    [[ $SECONDS -lt $deadline ]] || break
    sleep 0.1
  done
  while IFS= read -r line; do
    printf '%s\n' "$line" >&2
    [[ "$line" != "[setup.sh] Warning: "* ]] || add_warning "${line#"[setup.sh] Warning: "} (log: $HOUSEKEEPING_LOG)"
  done < "$HOUSEKEEPING_LOG"
  if [[ "$running" == true ]]; then
    line="assigning the ticket and moving its board card is still running in the background (log: $HOUSEKEEPING_LOG)"
    log "Warning: $line"
    add_warning "$line"
  elif [[ -z "$WARNINGS" ]]; then
    rm -f "$HOUSEKEEPING_LOG"
  fi
}

github_ops() {
  if [[ "$PROVIDER" != "github" ]]; then
    return
  fi
  # CROW-522: a GitHub-code workspace can track its tasks in Jira. In that case
  # $TICKET_URL is a Jira browse URL, not a GitHub issue — running `gh issue
  # edit`/project-status against it just logs `auto-assign failed`. Skip GitHub
  # issue housekeeping entirely when the task provider is Jira: assignment
  # happens via the jira MCP in-session, and the Jira In-Progress transition
  # happens in jira_ops() (CROW-529), not here.
  resolve_task_provider
  if [[ "$TASK_PROVIDER" == "jira" ]]; then
    log "Task provider is Jira; skipping GitHub issue auto-assign/project-status"
    return
  fi

  # Auto-assign
  if [[ "$SKIP_ASSIGN" != "true" && -n "$TICKET_URL" ]]; then
    log "Auto-assigning issue..."
    run_bounded gh issue edit "$TICKET_URL" --add-assignee @me >/dev/null || log "Warning: auto-assign failed"
  fi

  # Project status mutation
  if [[ "$SKIP_PROJECT_STATUS" != "true" && -n "$TICKET_URL" && -n "$TICKET_NUMBER" ]]; then
    log "Setting project status to In progress..."
    set_project_status || log "Warning: project status update failed"
  fi
}

# CROW-529: session-start status transition for Jira work items. setup.sh owns
# the GitHub Projects-v2 mutation (set_project_status) but there was no Jira
# equivalent, so a Jira-tasked session never left Backlog. Delegate to the Crow
# app — it resolves the mapped In-Progress status (jiraStatusMap, #523), fetches
# the issue's available transitions, and degrades gracefully when unavailable.
# Runs for any code provider (a Jira-tasked workspace may be GitHub- or
# GitLab-coded), so it lives outside github_ops. Best-effort, never fatal.
jira_ops() {
  resolve_task_provider
  [[ "$TASK_PROVIDER" == "jira" ]] || return 0
  [[ "$SKIP_PROJECT_STATUS" != "true" ]] || return 0
  [[ -n "$TICKET_URL" && -n "$SESSION_ID" ]] || return 0
  log "Transitioning Jira work item to In Progress..."
  run_bounded "$CROW_BIN" transition-ticket --session "$SESSION_ID" --to inProgress >/dev/null \
    || log "Warning: Jira status transition failed (non-fatal)"
}

set_project_status() {
  # Extract owner/repo from ticket URL
  local owner_repo
  owner_repo=$(echo "$TICKET_URL" | sed -n 's|https://github.com/\([^/]*/[^/]*\)/.*|\1|p')
  if [[ -z "$owner_repo" ]]; then
    return 1
  fi

  # Step 1: Get project item ID and project ID
  local item_query
  item_query=$(cat <<GRAPHQL
query {
  repository(owner: "${owner_repo%%/*}", name: "${owner_repo##*/}") {
    issue(number: $TICKET_NUMBER) {
      projectItems(first: 1) {
        nodes {
          id
          project { id }
        }
      }
    }
  }
}
GRAPHQL
  )

  local item_result
  item_result=$(run_bounded gh api graphql -f query="$item_query") || return 1
  local item_id project_id
  item_id=$(echo "$item_result" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
  project_id=$(echo "$item_result" | grep -o '"id":"[^"]*"' | tail -1 | cut -d'"' -f4)

  if [[ -z "$item_id" || -z "$project_id" || "$item_id" == "$project_id" ]]; then
    # CROW-790: no board to mutate — delegate to the app, which represents
    # In Progress with the `crow:in-progress` fallback label instead of
    # dropping the transition on the floor. Best-effort, never fatal.
    if [[ -n "$CROW_BIN" && -n "$SESSION_ID" ]]; then
      log "Issue not on any project, using the crow:in-progress label fallback"
      run_bounded "$CROW_BIN" transition-ticket --session "$SESSION_ID" --to inProgress >/dev/null \
        || log "Warning: in-progress label fallback failed (non-fatal)"
    else
      log "Issue not on any project, skipping status update"
    fi
    return 0
  fi

  # Step 2: Get Status field ID and "In progress" option ID
  local field_query
  field_query=$(cat <<GRAPHQL
query {
  node(id: "$project_id") {
    ... on ProjectV2 {
      field(name: "Status") {
        ... on ProjectV2SingleSelectField {
          id
          options { id name }
        }
      }
    }
  }
}
GRAPHQL
  )

  local field_result
  field_result=$(run_bounded gh api graphql -f query="$field_query") || return 1

  local field_id option_id
  field_id=$(echo "$field_result" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)

  # Extract "In progress" option — look for the option name then grab its id
  option_id=$(echo "$field_result" | tr ',' '\n' | grep -B1 '"In [Pp]rogress"' | grep -o '"id":"[^"]*"' | cut -d'"' -f4 | head -1)

  if [[ -z "$field_id" || -z "$option_id" ]]; then
    log "Could not find Status field or In progress option"
    return 1
  fi

  # Step 3: Set the value
  local mutation
  mutation=$(cat <<GRAPHQL
mutation {
  updateProjectV2ItemFieldValue(input: {
    projectId: "$project_id"
    itemId: "$item_id"
    fieldId: "$field_id"
    value: { singleSelectOptionId: "$option_id" }
  }) {
    projectV2Item { id }
  }
}
GRAPHQL
  )

  run_bounded gh api graphql -f query="$mutation" >/dev/null || return 1
  log "Project status set to In progress"
}

# ─── Prompt File ─────────────────────────────────────────────────────────────

write_prompt() {
  if [[ -z "$PROMPT_CONTENT" ]]; then
    log "No prompt content path provided, skipping prompt write"
    return
  fi

  if [[ ! -f "$PROMPT_CONTENT" ]]; then
    die "write_prompt" "Prompt content file not found: $PROMPT_CONTENT"
  fi

  local prompts_dir="$DEV_ROOT/.claude/prompts"
  mkdir -p "$prompts_dir"

  local prompt_dest="$prompts_dir/crow-prompt-$SESSION_NAME.md"

  # If prompt content path differs from destination, copy it
  if [[ "$PROMPT_CONTENT" != "$prompt_dest" ]]; then
    cp "$PROMPT_CONTENT" "$prompt_dest"
    log "Prompt copied to $prompt_dest"
  else
    log "Prompt already at $prompt_dest"
  fi
}

# ─── Launch Agent ───────────────────────────────────────────────────────────
#
# Dispatcher + per-agent launchers. The dispatcher resolves the agent kind
# (--agent-kind flag, then config.json, then claude-code default), invokes the
# matching launch_<kind> sub-launcher to build the --command string and create
# the terminal, then polls readiness centrally. Each sub-launcher mirrors the
# corresponding Swift `CodingAgent.autoLaunchCommand` in Packages/Crow{Claude,
# Cursor,Codex} so the skill and the in-app launch paths stay in agreement.

# Search a list of candidate paths and PATH for the first executable matching
# $token (or full path). Echoes the resolved path, or empty on failure.
# Usage: resolve_binary <path_token> <config_key> <candidate1> [candidate2 ...]
# (Implementation lives in the Binary discovery section above — CROW-484.)

# " --plugin-dir '<dir>'" when Crow's session skills are installed (crow#1989):
# a worktree is its own repository, so Claude Code never finds the skills in
# {devRoot}/.claude/skills. Keep the path in step with SessionSkills in Swift.
claude_skills_args() {
  local plugin="$DEV_ROOT/.claude/session-plugin"
  [[ -f "$plugin/.claude-plugin/plugin.json" ]] || return 0
  printf ' --plugin-dir %s' "$(posix_quote "$plugin")"
}

# The same skills for Codex: crowd keeps a copy in Codex's plugin cache, and
# only a launch with this override loads it. Keep it in step with
# CodexSessionSkills in Swift.
codex_skills_override() {
  local cache="${CODEX_HOME:-$HOME/.codex}/plugins/cache/crow-sessions/crow/local"
  [[ -f "$cache/.claude-plugin/plugin.json" ]] || return 0
  printf ' -c plugins.crow@crow-sessions.enabled=true'
}

launch_claude_code() {
  local prompt_path="$1"
  local override_bin="$2"   # from --agent-binary or legacy --claude-binary
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    bin=$(resolve_binary "claude" "claude-code" \
      "$HOME/.local/bin/claude" \
      "/usr/local/bin/claude" \
      "/opt/homebrew/bin/claude") || \
      die "launch_agent" "claude binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.claude-code in config.json"
  fi
  log "Resolved claude-code binary: $bin"

  # Build the agent launch command and hand it to crow at terminal-creation
  # time via --command. Crow holds the command and pastes it only once the
  # shell's line editor is live (the .shellReady sentinel), which is the
  # race-free replacement for the old `sleep 3` + `crow send` handshake that
  # intermittently dropped the launch into a not-yet-ready shell, leaving a
  # bare zsh with no agent (#408).
  #
  # The prompt stays in its file — `eval_prompt_launch` is expanded by the
  # TARGET shell at paste time, so the command sent over the socket is small
  # (no ARG_MAX / payload concern) and survives arbitrary prompt content (#957).
  local rc_args=""
  if is_remote_control_enabled; then
    # Keep building --rc here: crow's resolveClaudeInCommand only injects
    # remote-control flags for a bare `claude …` command, NOT a
    # `cd … && claude …` form, so setup.sh remains the source of truth.
    rc_args=" --rc --name $(posix_quote "$SESSION_NAME")"
    log "Remote control enabled — launching with --rc --name '$SESSION_NAME'"
  fi
  # CROW-402: prefix the launch line with the workspace gateway env (or `unset`
  # when there's none) so the deferred launch overrides any global ~/.zshrc
  # export. resolve_gateway_env is idempotent (it already ran in
  # write_settings_local), so this reuses its result without a second `op read`.
  # The assignments are intentionally not logged (the header value is a bearer
  # token). Placed immediately before $bin so the command-prefix
  # assignments bind to claude.
  resolve_gateway_env
  local gw_prefix
  gw_prefix=$(gateway_launch_prefix)
  # New coder views default to plan mode; the Settings → Automation
  # "Launch new coder views in auto permission mode" toggle opts the launch
  # into auto-accept instead (#586).
  local perm_mode="plan"
  if is_coder_view_auto_permission_enabled; then
    perm_mode="auto"
    log "coderViewAutoPermissionMode enabled — launching with --permission-mode auto"
  fi
  local launch_cmd="cd $WORKTREE_PATH && $(eval_prompt_launch "${gw_prefix}$bin$(claude_skills_args) --permission-mode $perm_mode$rc_args" "$prompt_path")"
  create_agent_terminal "Claude Code" "$launch_cmd"
}

launch_cursor() {
  local prompt_path="$1"
  local override_bin="$2"
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    # Cursor's CLI binary is named `agent`, not `cursor`. Candidate paths
    # mirror CursorAgent.cursorBinaryCandidates in CrowCursor.
    bin=$(resolve_binary "agent" "cursor" \
      "/opt/homebrew/bin/agent" \
      "/usr/local/bin/agent" \
      "$HOME/.local/bin/agent") || \
      die "launch_agent" "cursor binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.cursor in config.json"
  fi
  log "Resolved cursor binary: $bin"
  # Cursor: no --permission-mode, no --rc; pass the prompt as argv.
  # This intentionally uses CursorAgent's .job/.review first-launch argv
  # form (NOT the .work bare-`agent` form) so the unattended skill flow
  # feeds the prompt at launch — same divergence-from-Swift-.work
  # rationale that launch_claude_code uses for its prompt-argv form.
  local launch_cmd="cd $WORKTREE_PATH && $(eval_prompt_launch "$bin" "$prompt_path")"
  create_agent_terminal "Cursor" "$launch_cmd"
}

launch_codex() {
  local prompt_path="$1"
  local override_bin="$2"
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    bin=$(resolve_binary "codex" "codex" \
      "/opt/homebrew/bin/codex" \
      "/usr/local/bin/codex" \
      "$HOME/.local/bin/codex") || \
      die "launch_agent" "codex binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.codex in config.json"
  fi
  log "Resolved codex binary: $bin"
  # Codex 0.129+ accepts the initial prompt as a positional argv that
  # pre-fills the TUI composer — same mechanism Cursor's `agent` uses.
  # The prompt-argv form was deferred in MVP because older Codex CLIs
  # ignored extra argv; unblocked here (#492).
  #
  # `--no-alt-screen` (CROW-1319): Codex 0.157+ defaults to a fullscreen
  # alt-screen transcript that it scrolls only with captured mouse events,
  # and it declines to capture the mouse under crow-tmux.conf's `mouse off`.
  # That left the web terminal with nothing to scroll. Inline, Codex writes
  # its transcript into the pane's scrollback like Cursor does. Keep this in
  # step with OpenAICodexAgent.inlineRenderingFlag.
  #
  # CROW-1407: the gateway overrides (empty without an opted-in Corveil
  # gateway) go right after the binary, like CodexGatewayArgs in Swift.
  #
  # CROW-1410: `-c check_for_update_on_startup=false` keeps Codex's "Update
  # available" screen from stalling the launch. It also marks the command as
  # a Codex launch, which is what arms the daemon's watch for the
  # model-migration screen. Keep it in step with
  # CodexStartupNotices.configOverrides; it goes before the gateway overrides.
  local launch_cmd="cd $WORKTREE_PATH && $(eval_prompt_launch "$bin -c check_for_update_on_startup=false$(codex_gateway_overrides)$(codex_skills_override) --no-alt-screen" "$prompt_path")"
  create_agent_terminal "OpenAI Codex" "$launch_cmd"
}

launch_opencode() {
  local prompt_path="$1"
  local override_bin="$2"
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    bin=$(resolve_binary "opencode" "opencode" \
      "/opt/homebrew/bin/opencode" \
      "/usr/local/bin/opencode" \
      "$HOME/.local/bin/opencode" \
      "$HOME/.opencode/bin/opencode") || \
      die "launch_agent" "opencode binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.opencode in config.json"
  fi
  log "Resolved opencode binary: $bin"
  # OpenCode: headless `run` consumes the prompt, then `; --continue` opens
  # the interactive TUI with a fresh terminal stdin (#547). Brace group keeps
  # both commands gated on a successful `cd`.
  local launch_cmd="cd $WORKTREE_PATH && { $(eval_prompt_launch "$bin run" "$prompt_path"); $bin --continue; }"
  create_agent_terminal "OpenCode" "$launch_cmd"
}

# Print " --permission-mode default" when the grok at $1 is a Grok Build 2.x
# unified build, else nothing (CROW-1572). Grok 2.x opens a bare interactive
# TUI in Auto-review, a classifier mode; 1.x opens it in ask, and the seeded
# `.work` launch below has always relied on that. Mirrors Swift's
# `GrokVersionProbe` (first whole MAJOR.MINOR.PATCH token of `grok --version`,
# >= 2.0.0, a 2.0.0 pre-release doesn't count) and `GrokLaunchArgs.askModeFlag`.
# Fail-closed: a missing binary, a hang (killed after 3s, like the Swift probe's
# bound) or an unreadable banner prints nothing, which is today's 1.x line.
grok_ask_mode_flag() {
  local bin="$1" tmp pid watcher out word
  local -a words=()
  tmp=$(mktemp "${TMPDIR:-/tmp}/crow-grok-version.XXXXXX") || return 0
  "$bin" --version </dev/null >"$tmp" 2>&1 &
  pid=$!
  ( sleep 3; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" 2>/dev/null
  kill "$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  out=$(head -c 4096 "$tmp" 2>/dev/null)
  rm -f "$tmp"
  read -r -d '' -a words <<< "$out" || true
  for word in ${words[@]+"${words[@]}"}; do
    if [[ "$word" =~ ^[vV]?([0-9]+)\.([0-9]+)\.([0-9]+)(-([^+]+))?(\+.*)?$ ]]; then
      local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
      local pre="${BASH_REMATCH[5]}"
      if (( 10#$major > 2 )) || { (( 10#$major == 2 )) && { (( 10#$minor > 0 || 10#$patch > 0 )) || [[ -z "$pre" ]]; }; }; then
        printf '%s' " --permission-mode default"
      fi
      return 0
    fi
  done
  return 0
}

launch_grok() {
  local prompt_path="$1"
  local override_bin="$2"
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    bin=$(resolve_binary "grok" "grok" \
      "/opt/homebrew/bin/grok" \
      "/usr/local/bin/grok" \
      "$HOME/.local/bin/grok" \
      "$HOME/.grok/bin/grok") || \
      die "launch_agent" "grok binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.grok in config.json (note: 'grok' collides with superagent-ai/grok-cli — pin xAI's Grok Build there)"
  fi
  log "Resolved grok binary: $bin"
  # Grok 1.0.5 positional [PROMPT] seeds the *interactive* TUI
  # (`grok "fix the bug"`). `--prompt-file` / `-p` are single-turn headless
  # and a "turn" is the whole agentic loop, so the old
  # `--prompt-file; grok -c` chain blocked the TUI until the entire ticket
  # finished (CROW-1144). This `/crow-workspace` path only ever launches
  # `.work`, so we seed via `eval_prompt_launch` — same argv form as
  # Claude/Cursor/Codex — with `--` because grok 1.0.5 clap says to pass a
  # hyphen-leading operand as `-- --bogus`.
  #
  # ARG_MAX guard (128 KiB = GrokLaunchArgs.argvPromptByteLimit — keep in
  # lockstep): a seed past that falls back to the headless chain rather
  # than a `command too long` abort. Ticket prompts are small; the fallback
  # is the safety valve, not the happy path.
  #
  # Shell-quoting matches Swift exactly: `$bin`/`$prompt_path`/`$WORKTREE_PATH`
  # are POSIX single-quoted via `posix_quote` because `grok` collides with
  # superagent-ai/grok-cli, so pinning a (possibly spaced)
  # `defaults.binaries.grok` is the *expected* config here. Single quotes
  # (not double) so a `$`/backtick/`\` in the pinned path is preserved
  # literally rather than re-expanded when `crow new-terminal --command`
  # pastes it — exact parity with Swift's `GrokLaunchArgs.shellQuote`
  # (#861 review r10). No auto-permission flags (this path has never
  # emitted them; Crow Auto on `.work` is `autoLaunchCommand` / a restart).
  #
  # Grok Build 2.x (CROW-1572): `grok_ask_mode_flag` adds
  # `--permission-mode default` before `--`, so the seeded TUI opens in ask as
  # it does on 1.x instead of in 2.x's Auto-review. Empty on 1.x, which keeps
  # this line byte-for-byte unchanged.
  local ask_flag
  ask_flag=$(grok_ask_mode_flag "$bin")
  [[ -n "$ask_flag" ]] && log "grok is a 2.x unified build; seeding in ask mode (--permission-mode default)"
  local size
  size=$(wc -c < "$prompt_path" | tr -d '[:space:]')
  local launch_cmd
  if [[ "${size:-0}" -le 131072 ]]; then
    launch_cmd="cd $(posix_quote "$WORKTREE_PATH") && $(eval_prompt_launch "$(posix_quote "$bin")$ask_flag --" "$prompt_path")"
  else
    log "Grok work seed is ${size} bytes (>128KiB); falling back to headless --prompt-file"
    launch_cmd="cd $(posix_quote "$WORKTREE_PATH") && { $(posix_quote "$bin")$ask_flag --prompt-file $(posix_quote "$prompt_path"); $(posix_quote "$bin")$ask_flag -c; }"
  fi
  create_agent_terminal "Grok Build" "$launch_cmd"
}

launch_muse() {
  local prompt_path="$1"
  local override_bin="$2"
  local bin
  if [[ -n "$override_bin" ]]; then
    bin="$override_bin"
  else
    bin=$(resolve_binary "muse" "muse" \
      "/opt/homebrew/bin/muse" \
      "/usr/local/bin/muse" \
      "$HOME/.local/bin/muse" \
      "$HOME/.muse/bin/muse") || \
      die "launch_agent" "muse binary not found at PATH or known locations; provide --agent-binary or set defaults.binaries.muse in config.json (note: 'muse' collides with Muse Sequencer — pin Meta's Muse Code there)"
  fi
  log "Resolved muse binary: $bin"
  # Muse: any prompt arg is headless-only (`muse exec`), so exec
  # `--prompt-file` consumes the prompt, then `; resume` reopens the
  # interactive TUI. `--prompt-file` (not `$(cat …)`) so a large prompt
  # never becomes a giant argv. Brace group keeps both commands gated on
  # a successful `cd`. Mirrors the *no-auto-flags* form of
  # MuseLaunchArgs.firstLaunchChainedCommand: this `/crow-workspace` path
  # only ever launches `.work` (interactive). Trust the Crow-created
  # worktree so project hooks/skills/rules load. Never `--yolo`. Quoted
  # like Grok because `muse` is collision-prone and a spaced
  # `defaults.binaries.muse` pin is the expected escape hatch.
  local launch_cmd="cd $(posix_quote "$WORKTREE_PATH") && { $(posix_quote "$bin") exec --trust-workspace --prompt-file $(posix_quote "$prompt_path"); $(posix_quote "$bin") --trust-workspace resume; }"
  create_agent_terminal "Muse Code" "$launch_cmd"
}

# The SDK runtime's launch (#1622): no terminal. crowd starts the session's
# runner in its primary worktree, in plan mode (auto with
# coderViewAutoPermissionMode, as launch_claude_code), and sends the prompt as
# the first message. `crow start-agent` reads the prompt file itself and
# returns once the runner has taken it, or fails naming the step that didn't
# finish. For Claude Code, write_settings_local already put the hooks and the
# gateway env in the worktree's settings.local.json, which the runner's Claude
# Code reads. For Codex (crow#1872), crowd's launch preparation writes the
# worktree's .codex/hooks.json and trust, and hands the runner its gateway
# route and key itself; a refusal names what is missing (the host's codex, or
# a runner build that can't start Codex). OpenCode (crow#2037) and Grok Build
# (crow#2042) get their gateway the same way, and no hooks: their runner reports
# the session's state. So does Antigravity's (crow#2044), which crowd refuses in
# a workspace with a gateway.
launch_sdk() {
  local prompt_path="$1"
  local label
  label=$(agent_display_name "${SESSION_AGENT_KIND:-${SDK_AGENT_KIND:-claude-code}}")
  # Only an explicit --runtime sdk refuses these at parse_args; a session that
  # is sdk by the configured default gets here with them, so say they're unused.
  if [[ -n "$AGENT_BINARY" || -n "$CLAUDE_BINARY" ]]; then
    log "WARNING: --agent-binary / --claude-binary ignored: this session runs on the SDK runtime, whose agent binary comes from Crow's config (defaults.binaries)"
  fi
  # Remote control is a flag on the terminal's `claude` command line
  # (launch_claude_code); an SDK session has no terminal to carry it.
  if is_remote_control_enabled; then
    log "Remote control (--rc) is not applied: it is a terminal launch flag, and this SDK session has no terminal"
  fi
  local args=("$CROW_BIN" start-agent --session "$SESSION_ID")
  if [[ -n "$PROMPT_CONTENT" && -f "$prompt_path" ]]; then
    args+=(--prompt-file "$prompt_path")
  else
    log "No prompt was written; starting the agent without one"
  fi
  log "Starting $label on the SDK runtime..."
  local result
  if ! result=$("${args[@]}" 2>&1); then
    die "launch_agent" "crow start-agent failed: $result"
  fi
  log "$label started on the SDK runtime"

  "$CROW_BIN" select-session --session "$SESSION_ID" >/dev/null 2>&1 \
    || log "Warning: select-session failed"
}

# The session's runtime (#1622): new-session's answer, or for a session this
# run didn't create (--session-id), crowd's. Returns 1 when crowd can't say.
# Reads the session's agent kind with it, for the SDK launch's log lines.
resolve_session_runtime() {
  [[ -n "$SESSION_RUNTIME" ]] && return 0
  [[ -n "$SESSION_ID" ]] || return 1
  local gs_result
  gs_result=$("$CROW_BIN" get-session --session "$SESSION_ID" 2>/dev/null) || return 1
  SESSION_RUNTIME=$(json_val "agent_runtime" <<< "$gs_result")
  [[ -n "$SESSION_RUNTIME" ]] || SESSION_RUNTIME="terminal"
  [[ -n "$SESSION_AGENT_KIND" ]] || SESSION_AGENT_KIND=$(json_val "agent_kind" <<< "$gs_result")
}

# Shared terminal creation + readiness polling, used by every launch_<kind>.
# Sets TERMINAL_ID on success. Polls `crow list-terminals` for up to 15s.
create_agent_terminal() {
  local terminal_name="$1"
  local launch_cmd="$2"

  log "Creating terminal '$terminal_name' (deferred agent launch via --command)..."
  local term_result
  if ! term_result=$("$CROW_BIN" new-terminal --session "$SESSION_ID" \
    --cwd "$WORKTREE_PATH" \
    --name "$terminal_name" \
    --managed \
    --command "$launch_cmd" 2>&1); then
    die "new_terminal" "crow new-terminal failed: $term_result"
  fi

  # The RPC reports launch_failed when the tmux window could not be created
  # (e.g. new-window timed out under load) — don't pretend it launched.
  if grep -qE '"launch_failed"[[:space:]]*:[[:space:]]*true' <<< "$term_result"; then
    die "new_terminal" "crow could not create the terminal window: $term_result"
  fi

  TERMINAL_ID=$(json_val "terminal_id" <<< "$term_result")
  if [[ -z "$TERMINAL_ID" ]]; then
    die "new_terminal" "Could not parse terminal_id from: $term_result"
  fi
  log "Terminal created: $TERMINAL_ID"

  # Select session
  "$CROW_BIN" select-session --session "$SESSION_ID" >/dev/null 2>&1 \
    || log "Warning: select-session failed"

  # Verify the agent actually started rather than assuming success. Poll the
  # terminal's readiness (exposed on `crow list-terminals`) until it reaches
  # agentLaunched/shellReady. This is a warning, NOT a hard failure: the
  # workspace (worktree/session/metadata) is already set up, and crow's UI
  # shows a Retry affordance if the agent didn't start (#408).
  log "Waiting for the agent to launch..."
  local readiness="" attempt
  for attempt in $(seq 1 15); do
    local lt_result
    lt_result=$("$CROW_BIN" list-terminals --session "$SESSION_ID" 2>/dev/null) || true
    readiness=$(terminal_readiness "$TERMINAL_ID" "$lt_result")
    case "$readiness" in
      agentLaunched|shellReady)
        log "$terminal_name launched (readiness=$readiness)"
        return
        ;;
      failed|timedOut)
        log "WARNING: agent did not start (readiness=$readiness). The terminal" \
            "is up but the agent isn't running — use Retry in the Crow UI."
        return
        ;;
    esac
    sleep 1
  done
  log "WARNING: agent launch not confirmed after 15s (last readiness='${readiness:-unknown}')." \
      "The workspace is set up; check the Crow terminal and use Retry if needed."
}

launch_agent() {
  if [[ "$SKIP_LAUNCH" == "true" ]]; then
    log "Skipping agent launch (--skip-launch)"
    return
  fi

  # A git checkout is not enough — PR auto-link matches the *registered*
  # worktree branch (CROW-1218). Refuse to create the managed terminal until
  # crow list-worktrees shows one. add-worktree already died on failure;
  # this catches a skipped or swallowed registration (same class as #1166).
  if ! session_has_registered_worktree; then
    die "launch_agent" "session has no registered worktree with a branch; crow add-worktree must succeed before launch"
  fi

  local prompt_path="$DEV_ROOT/.claude/prompts/crow-prompt-$SESSION_NAME.md"

  # An SDK session's agent runs in a runner, never in a terminal (#1622).
  # Guessing "terminal" for a session crowd couldn't describe could put a
  # second agent on an SDK session, so that is a failure.
  if ! resolve_session_runtime; then
    die "launch_agent" "could not read session $SESSION_ID's runtime from crow get-session"
  fi
  if [[ "$SESSION_RUNTIME" == "sdk" ]]; then
    launch_sdk "$prompt_path"
    return
  fi
  if [[ "$RUNTIME" == "sdk" ]]; then
    die "launch_agent" "--runtime sdk, but session $SESSION_ID runs on the $SESSION_RUNTIME runtime"
  fi

  # Resolve agent kind: explicit flag > config.json (agentsByKind["work"]
  # then defaultAgentKind) > claude-code fallback.
  local kind="$AGENT_KIND"
  if [[ -z "$kind" ]]; then
    kind=$(read_agent_kind_from_config "work")
    log "Resolved agent kind from config: $kind"
  else
    log "Using agent kind from --agent-kind flag: $kind"
  fi

  # Pick the binary override. --agent-binary applies to any kind. The legacy
  # --claude-binary alias only applies when the resolved kind is claude-code.
  local override_bin="$AGENT_BINARY"
  if [[ -z "$override_bin" && "$kind" == "claude-code" && -n "$CLAUDE_BINARY" ]]; then
    override_bin="$CLAUDE_BINARY"
  fi

  case "$kind" in
    claude-code) launch_claude_code "$prompt_path" "$override_bin" ;;
    cursor)      launch_cursor "$prompt_path" "$override_bin" ;;
    codex)       launch_codex "$prompt_path" "$override_bin" ;;
    opencode)    launch_opencode "$prompt_path" "$override_bin" ;;
    grok)        launch_grok "$prompt_path" "$override_bin" ;;
    muse)        launch_muse "$prompt_path" "$override_bin" ;;
    antigravity) die "launch_agent" "$ANTIGRAVITY_NEEDS_SDK" ;;
    *) die "launch_agent" "Unknown agent kind: $kind (expected claude-code | cursor | codex | opencode | grok | antigravity | muse)" ;;
  esac
}

# ─── Result ──────────────────────────────────────────────────────────────────

emit_result() {
  local terminal_field=""
  if [[ -n "$TERMINAL_ID" ]]; then
    terminal_field=", \"terminal_id\": \"$TERMINAL_ID\""
  fi
  # `sdk` or `terminal` (#1622). An SDK session has no terminal_id.
  resolve_session_runtime || true

  printf '{"status":"ok","session_id":"%s"%s,"runtime":"%s","worktree_path":"%s","branch":"%s"%s%s}\n' \
    "$SESSION_ID" \
    "$terminal_field" \
    "${SESSION_RUNTIME:-terminal}" \
    "$WORKTREE_PATH" \
    "$BRANCH" \
    "$(retries_field)" \
    "$(warnings_field)"
}

# ─── Main ────────────────────────────────────────────────────────────────────

main() {
  parse_args "$@"
  if [[ "$FETCH_ONLY" == true ]]; then
    fetch_only
    return
  fi
  preflight

  validate_worktree_path
  check_antigravity
  setup_worktree
  create_session
  write_settings_local
  install_commit_hook
  start_housekeeping
  write_prompt
  launch_agent
  finish_housekeeping
  emit_result
}

# Only run when executed directly — sourcing (e.g. from tests) exposes the
# functions without kicking off a full workspace setup.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
